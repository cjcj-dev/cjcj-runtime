// Comprehensive Unit & Live-ELF Integration Test Suite for `rt_loader`
// (`cj_file_header.cj`, `func_desc.cj`, `image_registry.cj`, `elf_image.cj`, `type_info.cj`,
// `object_model.cj`, `type_layout.cj`, `cj_file_access.cj`) via Direct Pure-Cangjie ABI.

package rt_loader_test

import rt_loader.*
import rt_mem.{rawReadU8, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}
import rt_sys.{sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}

foreign func _CJMetadataStart(): Unit

class LoaderTestKlass {
    public var x: Int64 = 42
    public var next: ?LoaderTestKlass = None
}

var g_passed: Int64 = 0
var g_failed: Int64 = 0

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_loader_test: ${name}")
    }
}

func checkEqU64(name: String, actual: UInt64, expected: UInt64): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_loader_test: ${name}: expected ${expected}, got ${actual}")
    }
}

func checkEqI32(name: String, actual: Int32, expected: Int32): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_loader_test: ${name}: expected ${expected}, got ${actual}")
    }
}

func decodeToString(desc: UInt64, which: Int32): (Int32, String) {
    let buf = Array<UInt8>(512, repeat: 0u8)
    var status: Int32 = -1i32
    var sb = StringBuilder()
    unsafe {
        let h = acquireArrayRawData(buf)
        let r = funcDescDecodeString(desc, which, h.pointer, 512)
        status = r.status
        var i: Int64 = 0
        let n = if (r.len < 511) { r.len } else { 511 }
        while (i < n) {
            sb.append(Rune(UInt32(h.pointer.read(i))))
            i = i + 1
        }
        releaseArrayRawData(h)
    }
    return (status, sb.toString())
}

func testHeaderValidationAndGcFlags(): Unit {
    // Null and unaligned headers must be rejected
    check("null header rejected", !cjHeaderIsValid(0u64))
    check("unaligned header rejected", !cjHeaderIsValid(3u64))
    check("register null returns LOADER_ERR_NULL", loaderRegisterImage(0u64) == LOADER_ERR_NULL)

    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic header page", r.isOk())
    let page = r.valU64()

    // Bad magic / version
    rawWriteU32(page + CJ_HDR_OFF_MAGIC, 0xDEADBEEFu32)
    rawWriteU32(page + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    check("bad magic rejected", !cjHeaderIsValid(page))
    check("register bad magic returns LOADER_ERR_BAD_HEADER", loaderRegisterImage(page) == LOADER_ERR_BAD_HEADER)

    rawWriteU32(page + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(page + CJ_HDR_OFF_VERSION, 0x00000001u32)
    check("bad version rejected", !cjHeaderIsValid(page))

    rawWriteU32(page + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    check("valid magic+version accepted", cjHeaderIsValid(page))

    // Out-of-bounds table index returns empty range
    let badTbl = cjHeaderTable(page, -1)
    checkEqU64("negative table idx size=0", badTbl.size(), 0u64)
    let badTbl2 = cjHeaderTable(page, CJ_TABLE_COUNT)
    checkEqU64("overflow table idx size=0", badTbl2.size(), 0u64)

    // GC flags check
    var gf = CjGcFlags()
    checkEqI32("zero gcflags rejected", cjGcFlagsCheck(gf), CJ_GCFLAGS_ERR_NO_SAFEPOINT_OR_BARRIER)
    gf.withSafepoint = 1u8
    gf.withBarrier = 1u8
    checkEqI32("valid gcflags ok", cjGcFlagsCheck(gf), CJ_GCFLAGS_OK)
    gf.hasStackPointerMap = 2u8
    checkEqI32("bad stackPtrMap rejected", cjGcFlagsCheck(gf), CJ_GCFLAGS_ERR_BAD_STACK_PTR_MAP)
    gf.hasStackPointerMap = 1u8
    gf.stackGrowConfig = 2u8
    checkEqI32("bad stackGrow rejected", cjGcFlagsCheck(gf), CJ_GCFLAGS_ERR_BAD_STACK_GROW)

    // Split-size oracle (`MFunc.cpp:20-35`)
    checkEqU64("split(0) == 1000", UInt64(strPoolDictSplitSize(0u32)), 1000u64)
    checkEqU64("split(10000) == 1000", UInt64(strPoolDictSplitSize(10000u32)), 1000u64)
    checkEqU64("split(400000) == 2000", UInt64(strPoolDictSplitSize(400000u32)), 2000u64)
    checkEqU64("split(10000000) == 5000", UInt64(strPoolDictSplitSize(10000000u32)), 5000u64)

    // Null funcDesc decode
    let (nullSt, _) = decodeToString(0u64, FUNC_DESC_STR_NAME)
    checkEqI32("null desc decode status", nullSt, FD_DECODE_NULL_DESC)
    check("null funcDescDecodeAtOffset == 0", funcDescDecodeAtOffset(0u64, 8u32, CPointer<UInt8>(), 0) == 0)

    // Packed GCFlags + table helpers + SDK version C-string helper
    rawWriteU64(page + CJ_HDR_OFF_SDK_VERSION, page + 512u64)
    rawWriteU64(page + CJ_HDR_OFF_SDK_VERSION + 8u64, page + 520u64)
    rawWriteU64(page + 512u64, page + 600u64)
    rawWriteU8(page + 600u64, 48u8) // '0'
    rawWriteU8(page + 601u64, 0u8)
    let sdkCstr = cjHeaderSdkVersionCStr(page)
    check("cjHeaderSdkVersionCStr non-null", !sdkCstr.isNull() && unsafe { sdkCstr.read(0) } == 48u8)

    let gcTblOff = CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GC_FLAGS) * 16u64
    rawWriteU64(page + gcTblOff, page + 700u64)
    rawWriteU64(page + gcTblOff + 8u64, page + 704u64)
    rawWriteU8(page + 700u64, 1u8)
    rawWriteU8(page + 701u64, 1u8)
    rawWriteU8(page + 702u64, 1u8)
    rawWriteU8(page + 703u64, 0u8)
    checkEqU64("cjHeaderTableBegin(GC_FLAGS)", cjHeaderTableBegin(page, CJ_TABLE_GC_FLAGS), page + 700u64)
    checkEqU64("cjHeaderTableSize(GC_FLAGS)", UInt64(cjHeaderTableSize(page, CJ_TABLE_GC_FLAGS)), 4u64)
    checkEqU64("cjHeaderReadGcFlagsPacked", UInt64(cjHeaderReadGcFlagsPacked(page)), 0x0001_0101u64)
    checkEqI32("cjHeaderValidateGcFlags OK", cjHeaderValidateGcFlags(page), CJ_GCFLAGS_OK)

    let _ = sysMunmap(page, 4096u64)
}

@OverflowWrapping
func writeRel64(slotAddr: UInt64, targetAddr: UInt64): Unit {
    if (targetAddr == 0u64) {
        rawWriteU64(slotAddr, 0u64)
    } else {
        rawWriteU64(slotAddr, targetAddr - slotAddr)
    }
}

@OverflowWrapping
func testReflectMetadataDecoders(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic reflect arena", r.isOk())
    let base = r.valU64()

    // Strings in arena
    // +64: "myMethod\0", +80: "param0\0", +96: "instF\0", +112: "statF\0", +128: "CtorA\0"
    rawWriteU8(base + 64u64, 109u8); rawWriteU8(base + 65u64, 0u8) // "m"
    rawWriteU8(base + 80u64, 112u8); rawWriteU8(base + 81u64, 0u8) // "p"
    rawWriteU8(base + 96u64, 105u8); rawWriteU8(base + 97u64, 0u8) // "i"
    rawWriteU8(base + 112u64, 115u8); rawWriteU8(base + 113u64, 0u8) // "s"
    rawWriteU8(base + 128u64, 67u8); rawWriteU8(base + 129u64, 0u8) // "C"

    // Super TypeInfo at +256 (`fieldNum = 1`), Field TypeInfo at +384, Class TypeInfo at +512
    let superTi = base + 256u64
    let fieldTi = base + 384u64
    let classTi = base + 512u64
    rawWriteU8(superTi + TI_OFF_TYPE, UInt8(META_KIND_CLASS))
    rawWriteU8(superTi + TI_OFF_FIELD_NUM, 1u8) // super has 1 field -> child's fieldIdx=1 maps to local idx 0!
    rawWriteU8(fieldTi + TI_OFF_TYPE, 8u8) // Int64

    // Fields array at +640: [superFieldTi, fieldTi]
    let fieldsArr = base + 640u64
    rawWriteU64(fieldsArr + 0u64, superTi)
    rawWriteU64(fieldsArr + 8u64, fieldTi)

    // InstanceFieldInfo (16B) at +704: modifier=0x11, fieldIdx=1
    let instFi = base + 704u64
    rawWriteU32(instFi + IFI_OFF_MODIFIER, 0x11u32)
    rawWriteU32(instFi + IFI_OFF_FIELD_IDX, 1u32)

    // StaticFieldInfo (40B) at +736: name->+112, modifier=0x22, type=fieldTi
    let statFi = base + 736u64
    writeRel64(statFi + SFI_OFF_NAME, base + 112u64)
    rawWriteU32(statFi + SFI_OFF_MODIFIER, 0x22u32)
    rawWriteU64(statFi + SFI_OFF_TYPE, fieldTi)

    // ParameterInfo (32B) at +800: name->+80, index=3, type=fieldTi
    let paramInfo = base + 800u64
    writeRel64(paramInfo + PI_OFF_NAME, base + 80u64)
    rawWriteU32(paramInfo + PI_OFF_INDEX, 3u32)
    rawWriteU64(paramInfo + PI_OFF_TYPE, fieldTi)

    // GenericParameterInfo array at +848: [fieldTi]
    let genParamArr = base + 848u64
    rawWriteU64(genParamArr, fieldTi)

    // MethodInfo (64B) at +896: name->+64, modifier=0x33, actualCnt=2, genericCnt=1, entryPoint=0x401000, genericParams->+848
    let instMi = base + 896u64
    writeRel64(instMi + MI_OFF_NAME, base + 64u64)
    rawWriteU32(instMi + MI_OFF_MODIFIER, 0x33u32)
    rawWriteU8(instMi + MI_OFF_ACTUAL_PARAM_CNT, 2u8)
    rawWriteU8(instMi + MI_OFF_GENERIC_PARAM_CNT, 1u8)
    rawWriteU64(instMi + MI_OFF_ENTRYPOINT, 0x401000u64)
    writeRel64(instMi + MI_OFF_GENERIC_PARAMS, genParamArr)

    // Abstract MethodInfo (64B) at +976 (`entryPoint == 0`)
    let statMi = base + 976u64
    writeRel64(statMi + MI_OFF_NAME, base + 64u64)
    rawWriteU64(statMi + MI_OFF_ENTRYPOINT, 0u64)

    // FieldNames DataRefOffset64 array at +1056: slot 0 -> +96 ("i")
    let fieldNamesArr = base + 1056u64
    writeRel64(fieldNamesArr, base + 96u64)

    // ReflectInfo (40B header + 4 trailing DataRefOffset64 slots) at +1120
    let ri = base + 1120u64
    writeRel64(ri + RI_OFF_FIELD_NAMES, fieldNamesArr)
    rawWriteU32(ri + RI_OFF_MODIFIER, META_MODIFIER_BOXCLASS | 0x04u32)
    rawWriteU8(ri + RI_OFF_INST_FIELD_CNT, 1u8)
    rawWriteU8(ri + RI_OFF_STAT_FIELD_CNT, 1u8)
    rawWriteU32(ri + RI_OFF_INST_METHOD_CNT, 1u32)
    rawWriteU32(ri + RI_OFF_STAT_METHOD_CNT, 1u32)
    writeRel64(ri + RI_OFF_BASE + 0u64, instFi)
    writeRel64(ri + RI_OFF_BASE + 8u64, statFi)
    writeRel64(ri + RI_OFF_BASE + 16u64, instMi)
    writeRel64(ri + RI_OFF_BASE + 24u64, statMi)

    // Populate `classTi`
    rawWriteU8(classTi + TI_OFF_TYPE, UInt8(META_KIND_CLASS))
    rawWriteU8(classTi + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(classTi + TI_OFF_FIELDS, fieldsArr)
    rawWriteU64(classTi + TI_OFF_SUPER, superTi)
    rawWriteU64(classTi + TI_OFF_REFLECT, ri)

    // Enum TypeInfo at +1280, EnumInfo at +1408, EnumCtorInfo (16B) at +1504
    let enumTi = base + 1280u64
    let ei = base + 1408u64
    let ctor0 = base + 1504u64
    writeRel64(ctor0, base + 128u64) // "C"
    writeRel64(ei + EI_OFF_CTORS, ctor0)
    rawWriteU32(ei + EI_OFF_MODIFIER, 0x55u32)
    rawWriteU32(ei + EI_OFF_CTOR_CNT, 1u32)
    rawWriteU32(ei + EI_OFF_INST_METHOD_CNT, 1u32)
    rawWriteU32(ei + EI_OFF_STAT_METHOD_CNT, 1u32)
    writeRel64(ei + EI_OFF_BASE + 0u64, instMi)
    writeRel64(ei + EI_OFF_BASE + 8u64, statMi)
    rawWriteU8(enumTi + TI_OFF_TYPE, UInt8(META_KIND_ENUM))
    rawWriteU8(enumTi + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(enumTi + TI_OFF_REFLECT, ei)

    let classPtr = CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(classTi) })
    let enumPtr = CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(enumTi) })
    let paramPtr = CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(paramInfo) })

    checkEqU64("loaderGetTypeInfoModifier", UInt64(loaderGetTypeInfoModifier(classPtr)), UInt64(META_MODIFIER_BOXCLASS | 0x04u32))
    check("loaderIsBox true", loaderIsBox(classPtr))
    check("loaderIsBox false on enum", !loaderIsBox(enumPtr))
    checkEqU64("loaderGetQualifiedNameLength == 0", UInt64(loaderGetQualifiedNameLength(classPtr)), 0u64)
    loaderGetQualifiedName(classPtr, CPointer<UInt8>())

    checkEqU64("loaderGetNumOfInstanceFieldInfos == 1", UInt64(loaderGetNumOfInstanceFieldInfos(classPtr)), 1u64)
    checkEqU64("loaderGetNumOfStaticFieldInfos == 1", UInt64(loaderGetNumOfStaticFieldInfos(classPtr)), 1u64)
    checkEqU64("loaderGetNumOfInstanceMethodInfos == 1", UInt64(loaderGetNumOfInstanceMethodInfos(classPtr)), 1u64)
    checkEqU64("loaderGetNumOfStaticMethodInfos == 1", UInt64(loaderGetNumOfStaticMethodInfos(classPtr)), 1u64)

    let gotInstFi = loaderGetInstanceFieldInfo(classPtr, 0u32)
    let gotStatFi = loaderGetStaticFieldInfo(classPtr, 0u32)
    let gotInstMi = loaderGetInstanceMethodInfo(classPtr, 0u32)
    let gotStatMi = loaderGetStaticMethodInfo(classPtr, 0u32)
    checkEqU64("loaderGetInstanceFieldInfo addr", UInt64(gotInstFi.toUIntNative()), instFi)
    checkEqU64("loaderGetStaticFieldInfo addr", UInt64(gotStatFi.toUIntNative()), statFi)
    checkEqU64("loaderGetInstanceMethodInfo addr", UInt64(gotInstMi.toUIntNative()), instMi)
    checkEqU64("loaderGetStaticMethodInfo addr", UInt64(gotStatMi.toUIntNative()), statMi)

    checkEqU64("loaderGetInstanceFieldModifier", UInt64(loaderGetInstanceFieldModifier(gotInstFi)), 0x11u64)
    check("loaderGetInstanceFieldName == 'i'", unsafe { loaderGetInstanceFieldName(gotInstFi, classPtr).read(0) } == 105u8)
    checkEqU64("loaderGetInstanceFieldType", UInt64(loaderGetInstanceFieldType(gotInstFi, classPtr).toUIntNative()), fieldTi)

    checkEqU64("loaderGetStaticFieldModifier", UInt64(loaderGetStaticFieldModifier(gotStatFi)), 0x22u64)
    check("loaderGetStaticFieldName == 's'", unsafe { loaderGetStaticFieldName(gotStatFi).read(0) } == 115u8)
    checkEqU64("loaderGetStaticFieldType", UInt64(loaderGetStaticFieldType(gotStatFi).toUIntNative()), fieldTi)

    check("loaderGetMethodName == 'm'", unsafe { loaderGetMethodName(gotInstMi).read(0) } == 109u8)
    checkEqU64("loaderGetMethodModifier", UInt64(loaderGetMethodModifier(gotInstMi)), 0x33u64)
    check("loaderMethodEntryPointIsNull false", !loaderMethodEntryPointIsNull(gotInstMi))
    check("loaderMethodEntryPointIsNull true", loaderMethodEntryPointIsNull(gotStatMi))
    checkEqU64("loaderGetNumOfActualParameters == 2", UInt64(loaderGetNumOfActualParameters(gotInstMi)), 2u64)
    checkEqU64("loaderGetNumOfGenericParameters == 1", UInt64(loaderGetNumOfGenericParameters(gotInstMi)), 1u64)
    checkEqU64("loaderGetGenericParameterInfo(0)", UInt64(loaderGetGenericParameterInfo(gotInstMi, 0u32).toUIntNative()), fieldTi)
    check("loaderGetGenericParameterInfo(1) OOB -> null", loaderGetGenericParameterInfo(gotInstMi, 1u32).isNull())

    check("loaderGetParameterName == 'p'", unsafe { loaderGetParameterName(paramPtr).read(0) } == 112u8)
    checkEqU64("loaderGetParameterIndex == 3", UInt64(loaderGetParameterIndex(paramPtr)), 3u64)
    checkEqU64("loaderGetParameterType", UInt64(loaderGetParameterType(paramPtr).toUIntNative()), fieldTi)

    checkEqU64("loaderGetNumOfEnumConstructorInfos == 1", UInt64(loaderGetNumOfEnumConstructorInfos(enumPtr)), 1u64)
    let gotCtor = loaderGetEnumConstructorInfo(enumPtr, 0u32)
    checkEqU64("loaderGetEnumConstructorInfo(0)", UInt64(gotCtor.toUIntNative()), ctor0)
    check("loaderGetEnumConstructorName == 'C'", unsafe { loaderGetEnumConstructorName(gotCtor).read(0) } == 67u8)
    checkEqU64("enum loaderGetInstanceMethodInfo", UInt64(loaderGetInstanceMethodInfo(enumPtr, 0u32).toUIntNative()), instMi)
    checkEqU64("enum loaderGetStaticMethodInfo", UInt64(loaderGetStaticMethodInfo(enumPtr, 0u32).toUIntNative()), statMi)

    let _ = sysMunmap(base, 4096u64)
}

func testLiveSelfImageAndOracle(): Unit {
    // Keep LoaderTestKlass live so its TypeInfo is emitted in cjmeta_typeinfo
    let k = LoaderTestKlass()
    check("LoaderTestKlass x==42", k.x == 42)

    let f: CFunc<() -> Unit> = _CJMetadataStart
    let symHdr = UInt64(unsafe { CPointer<UInt8>(f) }.toUIntNative())
    check("symbol _CJMetadataStart valid", cjHeaderIsValid(symHdr))

    // Independent ELF64 /proc/self/exe + /proc/self/auxv oracle
    let scratchRes = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap scratch page", scratchRes.isOk())
    let scratch = scratchRes.valU64()
    let elfHdr = elfLocateMainMetadataHeader(scratch)
    checkEqU64("ELF self-discovery == _CJMetadataStart", elfHdr, symHdr)
    let _ = sysMunmap(scratch, 4096u64)

    // GCFlags on real compiled binary
    let gf = cjHeaderGcFlags(symHdr)
    checkEqI32("live binary gcflags OK", cjGcFlagsCheck(gf), CJ_GCFLAGS_OK)

    // Register via Pure-Cangjie ABI and verify idempotency
    let _ = loaderRegisterImage(symHdr)
    checkEqU64("live image count == 1", loaderLiveImageCount(), 1u64)
    let idxAgain = loaderRegisterImage(symHdr)
    check("duplicate register returns existing slot 0", idxAgain == 0)
    checkEqU64("live image count still 1 after dup", loaderLiveImageCount(), 1u64)

    // Inspect function ranges built from cjmeta_funcmap3
    let slot = loaderImageSlot(symHdr)
    check("live slot non-null", slot != 0u64)
    let rangeCnt = loaderSlotField(slot, SLOT_OFF_RANGE_COUNT)
    let compactCnt = loaderSlotField(slot, SLOT_OFF_COMPACT_RECORDS)
    let rejected = loaderSlotField(slot, SLOT_OFF_REJECTED_RECORDS)
    let outside = loaderSlotField(slot, SLOT_OFF_DESC_OUTSIDE_TABLE)
    check("function ranges > 10", rangeCnt > 10u64)
    check("compact funcmap populated", compactCnt > 10u64)
    checkEqU64("0 rejected funcmap records", rejected, 0u64)
    checkEqU64("0 descriptors outside func_desc table", outside, 0u64)

    // Binary search lookup on the first & last registered function + decode strings
    let arr = loaderSlotField(slot, SLOT_OFF_RANGES)
    let firstPC = rawReadU64(arr)
    let firstEnd = rawReadU64(arr + 8u64)
    let firstDesc = rawReadU64(arr + 16u64)
    checkEqU64("FindFuncDesc(firstPC) exact", loaderFindFuncDesc(firstPC), firstDesc)
    checkEqU64("FindFuncStart(firstPC) exact", loaderFindFuncStart(firstPC), firstPC)
    if (firstEnd > firstPC + 1u64) {
        checkEqU64("FindFuncDesc(firstPC+1) interior", loaderFindFuncDesc(firstPC + 1u64), firstDesc)
    }
    checkEqU64("FindFuncDesc(0) == 0", loaderFindFuncDesc(0u64), 0u64)

    // Scan decoded function names to verify our own test function & filename appear
    var foundSelfFunc = false
    var foundSelfFile = false
    var i = 0u64
    while (i < rangeCnt && !(foundSelfFunc && foundSelfFile)) {
        let d = rawReadU64(arr + i * LOADER_FUNC_RANGE_BYTES + 16u64)
        let (stN, name) = decodeToString(d, FUNC_DESC_STR_NAME)
        if (stN == FD_DECODE_OK && name.contains("testLiveSelfImageAndOracle")) {
            foundSelfFunc = true
            let (stF, fname) = decodeToString(d, FUNC_DESC_STR_FILENAME)
            if (stF == FD_DECODE_OK && fname.contains("rt_loader_test.cj")) {
                foundSelfFile = true
            }
        }
        i = i + 1u64
    }
    check("decoded own function name from cjmeta_stringpool", foundSelfFunc)
    check("decoded own filename rt_loader_test.cj", foundSelfFile)

    // TypeInfo & TypeTemplate tables
    let tiCount = cjImageRecordCount(symHdr, LOADER_KIND_TYPE_INFO)
    let ttCount = cjImageRecordCount(symHdr, LOADER_KIND_TYPE_TEMPLATE)
    check("TypeInfo table non-empty", tiCount > 10u64)
    check("TypeTemplate table non-empty", ttCount > 0u64)

    // Find LoaderTestKlass by exact TypeInfo name
    let targetName = "rt_loader_test:LoaderTestKlass"
    let nameBytes = targetName.toArray()
    var foundTi = 0u64
    unsafe {
        let h = acquireArrayRawData(nameBytes)
        foundTi = loaderFindRecordByName(LOADER_KIND_TYPE_INFO, h.pointer, nameBytes.size)
        releaseArrayRawData(h)
    }
    check("found rt_loader_test:LoaderTestKlass TypeInfo", foundTi != 0u64)
    check("loaderIsStaticTypeInfo(foundTi) == true", loaderIsStaticTypeInfo(foundTi))
    check("loaderIsStaticTypeInfo(foundTi+8) == false", !loaderIsStaticTypeInfo(foundTi + 8u64))
    check("loaderIsStaticTypeInfo(0) == false", !loaderIsStaticTypeInfo(0u64))

    // Static GC roots & global init funcs
    check("gc roots table readable", cjImageGcRootCount(symHdr) > 0u64)
    let initCnt = cjImageGlobalInitCount(symHdr)
    check("global init func table readable", initCnt > 0u64)
    if (initCnt > 0u64) {
        check("first global init func non-null", cjImageGlobalInitFunc(symHdr, 0u64) != 0u64)
    }

    // Unload via Pure-Cangjie ABI and confirm lookup returns 0
    let _ = loaderUnregisterImage(symHdr)
    checkEqU64("live image count == 0 after unload", loaderLiveImageCount(), 0u64)
    checkEqU64("FindFuncDesc after unload == 0", loaderFindFuncDesc(firstPC), 0u64)
    check("IsStaticTypeInfo after unload == false", !loaderIsStaticTypeInfo(foundTi))
    check("double unload returns false", !loaderUnregisterImage(symHdr))
}

// Writes `text` plus a terminating NUL at `addr`.
func putCStr(addr: UInt64, text: String): UInt64 {
    let bytes = text.toArray()
    var i = 0
    while (i < bytes.size) {
        rawWriteU8(addr + UInt64(i), bytes[i])
        i = i + 1
    }
    rawWriteU8(addr + UInt64(bytes.size), 0u8)
    return addr
}

func putRef(slot: UInt64, target: UInt64): Unit {
    rawWriteU64(slot, target - slot)
}

func testObjectModelAccessors(): Unit {
    let r = sysMmap(0u64, 8192u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap object model page", r.isOk())
    let p = r.valU64()

    // PackageInfo: pkg -> related; pkg has 2 TypeInfo, 2 TypeTemplate (first null), 1 method, 2 fields
    let pkg = p
    let rel = p + 0x100u64
    let ti0 = p + 0x200u64
    let ti1 = p + 0x280u64
    let ti2 = p + 0x300u64
    let tt1 = p + 0x380u64
    rawWriteU64(pkg, rel)
    rawWriteU32(pkg + 8u64, 2u32)
    rawWriteU32(pkg + 12u64, 2u32)
    rawWriteU32(pkg + 16u64, 1u32)
    rawWriteU32(pkg + 20u64, 2u32)
    rawWriteU64(pkg + 72u64, ti0)
    rawWriteU64(pkg + 80u64, ti1)
    rawWriteU64(pkg + 96u64, tt1)
    putRef(pkg + 104u64, p + 0xF00u64)
    putRef(pkg + 112u64, p + 0xF10u64)
    putRef(pkg + 120u64, p + 0xF20u64)
    rawWriteU32(rel + 8u64, 1u32)
    rawWriteU64(rel + 72u64, ti2)
    rawWriteU64(ti0, putCStr(p + 0x1000u64, "pkg:Ab"))
    rawWriteU64(ti1, putCStr(p + 0x1010u64, "pkg:A"))
    rawWriteU64(ti2, putCStr(p + 0x1020u64, "rel:C"))
    rawWriteU64(tt1, putCStr(p + 0x1030u64, "pkg:T"))
    let key = p + 0x1100u64
    checkEqU64("pkg name exact, not prefix", omPackageGetTypeInfoByName(pkg, putCStr(key, "pkg:A")), ti1)
    checkEqU64("pkg name first", omPackageGetTypeInfoByName(pkg, putCStr(key, "pkg:Ab")), ti0)
    checkEqU64("pkg name via related", omPackageGetTypeInfoByName(pkg, putCStr(key, "rel:C")), ti2)
    checkEqU64("pkg name missing", omPackageGetTypeInfoByName(pkg, putCStr(key, "pkg:")), 0u64)
    checkEqU64("template skips null slot", omPackageGetTypeTemplateByName(pkg, putCStr(key, "pkg:T")), tt1)
    checkEqU64("template missing", omPackageGetTypeTemplateByName(pkg, putCStr(key, "pkg:A")), 0u64)
    checkEqU64("pkg index", omPackageGetTypeInfo(pkg, 1u32), ti1)
    checkEqU64("global method", omPackageGetGlobalMethodInfo(pkg, 0u32), p + 0xF00u64)
    checkEqU64("global field 1", omPackageGetGlobalFieldInfo(pkg, 1u32), p + 0xF20u64)

    // ReflectInfo: 2 instance fields, 1 static field, 1 instance method, 2 static methods
    let ri = p + 0x400u64
    rawWriteU32(ri + 8u64, 0x5000_0004u32)
    rawWriteU32(ri + 12u64, 0x0001_0002u32)
    rawWriteU32(ri + 16u64, 1u32)
    rawWriteU32(ri + 20u64, 2u32)
    var i = 0u64
    while (i < 6u64) {
        putRef(ri + 40u64 + i * 8u64, p + 0xE00u64 + i)
        i = i + 1u64
    }
    checkEqU64("ri instance field 1", omReflectGetInstanceFieldInfo(ri, 1u32), p + 0xE01u64)
    checkEqU64("ri static field 0", omReflectGetStaticFieldInfo(ri, 0u32), p + 0xE02u64)
    checkEqU64("ri instance method 0", omReflectGetInstanceMethodInfo(ri, 0u32), p + 0xE03u64)
    checkEqU64("ri static method 1", omReflectGetStaticMethodInfo(ri, 1u32), p + 0xE05u64)
    let _ = omReflectSetInstanceMethodInfo(ri, 0u32, p + 0xD00u64)
    let _ = omReflectSetStaticMethodInfo(ri, 1u32, p + 0xD10u64)
    checkEqU64("ri set instance method", omReflectGetInstanceMethodInfo(ri, 0u32), p + 0xD00u64)
    checkEqU64("ri set static method", omReflectGetStaticMethodInfo(ri, 1u32), p + 0xD10u64)
    checkEqU64("ri neighbour untouched", omReflectGetStaticMethodInfo(ri, 0u32), p + 0xE04u64)
    check("ri reflect version bits 28|30", omReflectGetReflectVersion(ri) == 5u32)
    let names = p + 0x500u64
    let _ = omReflectSetFieldNames(ri, names)
    putRef(names + 8u64, p + 0x1010u64)
    checkEqU64("ri field name 1", omReflectGetFieldName(ri, 1u32), p + 0x1010u64)

    // EnumInfo: 1 instance method, 1 static method
    let ei = p + 0x600u64
    rawWriteU32(ei + 8u64, 0x2020_0000u32)
    rawWriteU32(ei + 16u64, 1u32)
    rawWriteU32(ei + 20u64, 1u32)
    let _ = omEnumSetInstanceMethodInfo(ei, 0u32, p + 0xC00u64)
    let _ = omEnumSetStaticMethodInfo(ei, 0u32, p + 0xC10u64)
    checkEqU64("ei instance slot", rawReadU64(ei + 40u64), p + 0xC00u64 - (ei + 40u64))
    checkEqU64("ei instance method", omEnumGetInstanceMethodInfo(ei, 0u32), p + 0xC00u64)
    checkEqU64("ei static method", omEnumGetStaticMethodInfo(ei, 0u32), p + 0xC10u64)
    check("ei reflect version bit 29", omEnumGetReflectVersion(ei) == 2u32)
    let dbg = p + 0x700u64
    let _ = omEnumDebugSetEnumCtors(dbg, p + 0xB00u64)
    checkEqU64("enum debug ctors", rawReadU64(dbg), 0x400u64)

    // TypeInfo over the ReflectInfo (kind CLASS = -128)
    rawWriteU8(ti0 + 8u64, 0x80u8)
    rawWriteU64(ti0 + 40u64, 0x1234u64)
    rawWriteU64(ti0 + 88u64, ri)
    check("ti reflection off: modifier", omTypeGetModifier(ti0) == 0x8000_0000u32)
    check("ti reflection off: count", omTypeGetNumOfInstanceFieldInfos(ti0) == 0u32)
    check("ti reflection off: version", omTypeGetReflectionVersion(ti0) == 0u32)
    let _ = omTypeSetFlagHasRefField(ti0)
    check("ti ref flag alone does not enable reflection", omTypeReflectIsEnable(ti0) == 0u32)
    rawWriteU8(ti0 + 9u64, 0x40u8)
    let _ = omTypeSetFlagHasRefField(ti0)
    check("ti flag keeps reflection bit", omTypeReflectIsEnable(ti0) == 1u32)
    checkEqU64("ti flag byte", (rawReadU64(ti0 + 8u64) >> 8) & 0xFFu64, 0x41u64)
    check("ti modifier", omTypeGetModifier(ti0) == 0x5000_0004u32)
    check("ti version", omTypeGetReflectionVersion(ti0) == 5u32)
    check("ti instance fields", omTypeGetNumOfInstanceFieldInfos(ti0) == 2u32)
    check("ti static fields", omTypeGetNumOfStaticFieldInfos(ti0) == 1u32)
    check("ti instance methods", omTypeGetNumOfInstanceMethodInfos(ti0) == 1u32)
    check("ti static methods", omTypeGetNumOfStaticMethodInfos(ti0) == 2u32)
    checkEqU64("ti reflect info", omTypeGetReflectInfo(ti0), ri)
    checkEqU64("ti instance field", omTypeGetInstanceFieldInfo(ti0, 0u32), p + 0xE00u64)
    checkEqU64("ti static field", omTypeGetStaticFieldInfo(ti0, 0u32), p + 0xE02u64)
    checkEqU64("ti instance method", omTypeGetInstanceMethodInfo(ti0, 0u32), p + 0xD00u64)
    checkEqU64("ti static method", omTypeGetStaticMethodInfo(ti0, 0u32), p + 0xE04u64)
    check("class is not enum ctor", omTypeIsEnumCtor(ti0) == 0u32)
    checkEqU64("non-generic finalizer", omTypeGetFinalizeMethod(ti0), 0x1234u64)

    // Generic instantiation: field tables and finalizer come from the template
    rawWriteU8(ti1 + 8u64, 0x80u8)
    rawWriteU8(ti1 + 9u64, 0x40u8)
    rawWriteU8(ti1 + 29u64, 1u8)
    rawWriteU64(ti1 + 40u64, tt1)
    rawWriteU64(tt1 + 32u64, 0x5678u64)
    rawWriteU64(tt1 + 40u64, ri)
    checkEqU64("generic finalizer", omTypeGetFinalizeMethod(ti1), 0x5678u64)
    check("generic with non-reflective template", omTypeGetNumOfInstanceFieldInfos(ti1) == 0u32)
    check("template reflection off", omTemplateReflectIsEnable(tt1) == 0u32)
    rawWriteU8(tt1 + 9u64, 0x40u8)
    check("template reflection on", omTemplateReflectIsEnable(tt1) == 1u32)
    check("generic instance fields", omTypeGetNumOfInstanceFieldInfos(ti1) == 2u32)
    checkEqU64("generic static field", omTypeGetStaticFieldInfo(ti1, 0u32), p + 0xE02u64)
    rawWriteU8(ti2 + 8u64, 0xFFu8)
    check("open generic modifier", omTypeGetModifier(ti2) == 0x8000_0000u32)

    // Enum kinds: ENUM = 23, TEMP_ENUM = -124
    rawWriteU8(ti2 + 8u64, 23u8)
    check("enum ctor without metadata", omTypeIsEnumCtor(ti2) == 1u32)
    rawWriteU64(ti2 + 88u64, ei)
    rawWriteU8(ti2 + 9u64, 0x40u8)
    check("enum ctor modifier bit", omTypeIsEnumCtor(ti2) == 1u32)
    checkEqU64("enum static method", omTypeGetStaticMethodInfo(ti2, 0u32), p + 0xC10u64)
    rawWriteU32(ei + 8u64, 0x2000_0000u32)
    check("enum without ctor bit", omTypeIsEnumCtor(ti2) == 0u32)
    rawWriteU8(tt1 + 8u64, 0x84u8)
    rawWriteU64(tt1 + 40u64, 0u64)
    check("template enum ctor", omTemplateIsEnumCtor(tt1) == 1u32)

    // MethodInfo / ParameterInfo / InstanceFieldInfo
    let mi = p + 0x800u64
    rawWriteU32(mi + 8u64, 0x0010_0000u32)
    rawWriteU32(mi + 12u64, 0x0002_0003u32)
    rawWriteU64(mi + 16u64, 0xABCDu64)
    checkEqU64("mi entry point", omMethodGetEntryPoint(mi), 0xABCDu64)
    check("mi sret3", omMethodHasSRet(mi) == 1u32)
    rawWriteU32(mi + 8u64, 0x0021_0000u32)
    check("mi no sret", omMethodHasSRet(mi) == 0u32)
    let _ = omMethodSetMethodName(mi, p + 0x1000u64)
    let _ = omMethodSetActualParameterInfos(mi, p + 0x900u64)
    let _ = omMethodSetGenericParameterInfos(mi, p + 0x980u64)
    checkEqU64("mi name", rawReadU64(mi), 0x800u64)
    checkEqU64("mi actual params", rawReadU64(mi + 48u64), 0xD0u64)
    checkEqU64("mi generic params", rawReadU64(mi + 56u64), 0x148u64)
    rawWriteU64(p + 0x988u64, 0x77u64)
    checkEqU64("mi generic param 1", omMethodGetGenericParameterInfo(mi, 1u32), 0x77u64)
    checkEqU64("mi generic param out of range", omMethodGetGenericParameterInfo(mi, 2u32), 0u64)
    let _ = omParameterSetName(p + 0xA00u64, p + 0x1000u64)
    checkEqU64("parameter name", rawReadU64(p + 0xA00u64), 0x600u64)
    check("instance field modifier", omInstanceFieldGetModifier(ri + 8u64) == 0x5000_0004u32)
    let _ = sysMunmap(p, 8192u64)
}

func testTypeInfoFastMap(): Unit {
    let r = sysMmap(0u64, 8192u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("fast map mmap", !r.isErr())
    if (r.isErr()) {
        return
    }
    let p = r.valU64()
    let map = p
    let table = p + 0x40u64
    let slots = p + 0x80u64
    let args = p + 0x200u64
    let gen = p + 0x240u64
    checkEqU64("capacity floor", tiFastMapNormalizeCapacity(0u64), 8u64)
    checkEqU64("capacity exact", tiFastMapNormalizeCapacity(16u64), 16u64)
    checkEqU64("capacity round up", tiFastMapNormalizeCapacity(4097u64), 8192u64)
    // Reference values of the C++ ComputeHash, computed independently.
    rawWriteU64(args, 0x1000u64)
    rawWriteU64(args + 8u64, 0x2000u64)
    checkEqU64("hash arity 0", tiFastMapComputeHash(0x4000u64, 0u32, args), 0x4b896690574433d1u64)
    checkEqU64("hash arity 2", tiFastMapComputeHash(0x4000u64, 2u32, args), 0x30040233afa42448u64)

    rawWriteU64(map, table)
    rawWriteU64(map + 8u64, 7u64)
    rawWriteU64(table, 8u64)
    rawWriteU64(table + 16u64, slots)
    checkEqU64("empty table", tiFastMapGet(map, 0x4000u64, 1u32, args, gen), 0u64)
    checkEqU64("generation observed", rawReadU64(gen), 7u64)
    // Every entry shares one home slot, so each insert and lookup probes, with wrap-around.
    var i = 0u64
    while (i < 8u64) {
        let e = p + 0x400u64 + i * 64u64
        rawWriteU64(e, 0x100Eu64)
        rawWriteU64(e + 8u64, 0x4000u64)
        rawWriteU32(e + 16u64, 1u32)
        rawWriteU64(e + 24u64, 0x1000u64 + i)
        rawWriteU64(e + 48u64, 0x9000u64 + i)
        check("insert", tiFastMapInsertIntoTable(table, e) == 1u32)
        i = i + 1u64
    }
    checkEqU64("size", rawReadU64(table + 8u64), 8u64)
    checkEqU64("first home slot", rawReadU64(slots + 48u64), p + 0x400u64)
    checkEqU64("probe wraps", rawReadU64(slots), p + 0x480u64)
    check("full table refuses", tiFastMapInsertIntoTable(table, p + 0x400u64) == 0u32)
    checkEqU64("full table size kept", rawReadU64(table + 8u64), 8u64)
    rawWriteU64(args, 0x1005u64)
    checkEqU64("find after probing", tiFastMapFindInTable(table, 0x100Eu64, 0x4000u64, 1u32, args), p + 0x540u64)
    checkEqU64("template mismatch", tiFastMapFindInTable(table, 0x100Eu64, 0x4008u64, 1u32, args), 0u64)
    checkEqU64("arity mismatch", tiFastMapFindInTable(table, 0x100Eu64, 0x4000u64, 0u32, args), 0u64)
    checkEqU64("hash mismatch", tiFastMapFindInTable(table, 0x1006u64, 0x4000u64, 1u32, args), 0u64)
    rawWriteU64(args, 0x1009u64)
    checkEqU64("argument mismatch", tiFastMapFindInTable(table, 0x100Eu64, 0x4000u64, 1u32, args), 0u64)

    // Get computes the hash itself
    rawWriteU64(table, 16u64)
    rawWriteU64(table + 8u64, 0u64)
    rawWriteU64(table + 16u64, p + 0x300u64)
    let e = p + 0x700u64
    rawWriteU64(args, 0x1000u64)
    rawWriteU64(e, tiFastMapComputeHash(0x4000u64, 2u32, args))
    rawWriteU64(e + 8u64, 0x4000u64)
    rawWriteU32(e + 16u64, 2u32)
    rawWriteU64(e + 24u64, 0x1000u64)
    rawWriteU64(e + 32u64, 0x2000u64)
    rawWriteU64(e + 48u64, 0xDE5Cu64)
    check("insert hashed", tiFastMapInsertIntoTable(table, e) == 1u32)
    checkEqU64("get hit", tiFastMapGet(map, 0x4000u64, 2u32, args, gen), 0xDE5Cu64)
    rawWriteU64(gen, 0x55u64)
    checkEqU64("get above inline arity", tiFastMapGet(map, 0x4000u64, 4u32, args, gen), 0u64)
    checkEqU64("generation untouched above inline arity", rawReadU64(gen), 0x55u64)

    // Residence ranges: unsorted, overlapping, duplicate, adjacent, empty and wrapping inputs
    let src = p + 0x1000u64
    let dst = p + 0x1200u64
    let input: Array<UInt64> = [0x9000u64, 0x100u64, 0x1000u64, 0x100u64, 0x1080u64, 0x200u64, 0x1000u64, 0x100u64,
        0x1280u64, 0x10u64, 0x5000u64, 0u64, 0xFFFF_FFFF_FFFF_FF00u64, 0x200u64]
    var k = 0
    while (k < input.size) {
        rawWriteU64(src + UInt64(k) * 8u64, input[k])
        k = k + 1
    }
    checkEqU64("range count", tiRangesBuild(src, 7u64, dst), 3u64)
    checkEqU64("merged start", rawReadU64(dst), 0x1000u64)
    checkEqU64("merged end", rawReadU64(dst + 8u64), 0x1280u64)
    checkEqU64("adjacent start", rawReadU64(dst + 16u64), 0x1280u64)
    checkEqU64("adjacent end", rawReadU64(dst + 24u64), 0x1290u64)
    checkEqU64("last start", rawReadU64(dst + 32u64), 0x9000u64)
    checkEqU64("last end", rawReadU64(dst + 40u64), 0x9100u64)
    checkEqU64("no ranges", tiRangesBuild(src, 0u64, dst), 0u64)
    let _ = sysMunmap(p, 8192u64)
}

func testCjFileMetaLoad(): Unit {
    let r = sysMmap(0u64, 8192u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("file meta mmap", !r.isErr())
    if (r.isErr()) {
        return
    }
    let hdr = r.valU64()
    let meta = hdr + 0x400u64
    let sections = hdr + 0x600u64
    let flags = hdr + 0x900u64
    rawWriteU32(hdr, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + 4u64, CJ_METADATA_VERSION_V2)
    var i = 0u64
    while (i < UInt64(CJ_TABLE_COUNT)) {
        rawWriteU64(hdr + 32u64 + i * 16u64, 0x10000u64 + i * 0x1000u64)
        rawWriteU64(hdr + 40u64 + i * 16u64, 0x10000u64 + i * 0x1000u64 + (i + 1u64) * 8u64)
        i = i + 1u64
    }
    // Empty table: begin == end
    rawWriteU64(hdr + 40u64 + UInt64(CJ_TABLE_TYPE_FIELDS) * 16u64, 0x10000u64 + UInt64(CJ_TABLE_TYPE_FIELDS) * 0x1000u64)
    rawWriteU64(hdr + 32u64 + UInt64(CJ_TABLE_GC_FLAGS) * 16u64, flags)
    rawWriteU64(hdr + 40u64 + UInt64(CJ_TABLE_GC_FLAGS) * 16u64, flags + 4u64)
    rawWriteU32(flags, 0x0100_0101u32)
    let _ = cjFileMetaLoad(hdr, meta)
    let tables = [CJ_TABLE_STACK_MAP, CJ_TABLE_TYPE_INFO, CJ_TABLE_FUNC_DESC, CJ_TABLE_GLOBAL_INIT_FUNC, CJ_TABLE_GC_TIB,
        CJ_TABLE_EXTENSION_DATA, CJ_TABLE_INNER_TYPE_EXTENSIONS, CJ_TABLE_OUTER_TYPE_EXTENSIONS, CJ_TABLE_STATIC_GI]
    var k = 0
    while (k < tables.size) {
        let t = UInt64(tables[k])
        checkEqU64("meta size", rawReadU64(meta + UInt64(k) * 16u64), (t + 1u64) * 8u64)
        checkEqU64("meta base", rawReadU64(meta + UInt64(k) * 16u64 + 8u64), 0x10000u64 + t * 0x1000u64)
        k = k + 1
    }
    checkEqU64("meta gc flags", rawReadU64(meta + 144u64), 0x0100_0101u64)
    checkEqU64("meta package info size", rawReadU64(meta + 152u64), 128u64)
    checkEqU64("meta package info base", rawReadU64(meta + 160u64), 0x1F000u64)
    checkEqU64("meta gc roots", rawReadU64(meta + 168u64), 0x16000u64)
    checkEqU64("meta gc root count", rawReadU64(meta + 176u64), 7u64)
    checkEqU64("meta type ext size", rawReadU64(meta + 184u64), 152u64)
    checkEqU64("meta type ext base", rawReadU64(meta + 192u64), 0x22000u64)

    checkEqU64("sections without sdk version", cjFileRecordMetaSections(hdr, sections), 19u64)
    rawWriteU64(hdr + 16u64, 0x7000u64)
    rawWriteU64(hdr + 24u64, 0x7008u64)
    let n = cjFileRecordMetaSections(hdr, sections)
    checkEqU64("sections", n, 20u64)
    checkEqU64("section 0 end", rawReadU64(sections + 8u64), hdr + 336u64)
    checkEqU64("section 1 sdk", rawReadU64(sections + 16u64), 0x7000u64)
    check("contain first byte", cjFileMetaSectionsContain(sections, n, 0x10000u64) == 1u32)
    check("contain end is exclusive", cjFileMetaSectionsContain(sections, n, 0x10008u64) == 0u32)
    check("contain last section", cjFileMetaSectionsContain(sections, n, 0x22097u64) == 1u32)
    check("contain empty table", cjFileMetaSectionsContain(sections, n, 0x19000u64) == 0u32)
    let _ = sysMunmap(hdr, 8192u64)
}

func testTypeInfoSubtypeAndDispatchLeaves(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap subtype/dispatch metadata", r.isOk())
    let p = r.valU64()
    let child = p + 0x100u64
    let base = p + 0x180u64
    let itf = p + 0x200u64
    let ed = p + 0x280u64
    let funcs = p + 0x340u64
    let vext = p + 0x400u64
    let out = p + 0x480u64

    rawWriteU8(child + TI_OFF_TYPE, 0x80u8)
    rawWriteU8(base + TI_OFF_TYPE, 0x80u8)
    rawWriteU8(itf + TI_OFF_TYPE, 0x81u8)
    rawWriteU8(child + TI_OFF_VALID_INHERIT_NUM, 1u8)
    rawWriteU8(child + TI_OFF_VALID_INHERIT_NUM + 1u64, 0u8)
    rawWriteU32(child + TI_OFF_UUID, 0x101u32)
    rawWriteU32(base + TI_OFF_UUID, 0x202u32)
    rawWriteU32(itf + TI_OFF_UUID, 0x303u32)
    rawWriteU64(child + TI_OFF_SUPER, base)
    rawWriteU64(child + TI_OFF_VEXT, vext)
    rawWriteU64(vext, ed)
    rawWriteU8(ed + 4u64, 1u8)
    rawWriteU8(ed + 5u64, 7u8)
    rawWriteU8(ed + 6u64, 1u8)
    rawWriteU8(ed + 7u64, 0u8)
    rawWriteU64(ed + 16u64, itf)
    rawWriteU64(ed + 32u64, funcs)
    rawWriteU64(funcs, 0xDEADu64)
    rawWriteU64(funcs + 8u64, child)

    checkEqU64("subtype vext ptr", rawReadU64(child + TI_OFF_VEXT), vext)
    checkEqU64("subtype vext first ed", rawReadU64(vext), ed)
    checkEqU64("subtype valid inherit count", UInt64(rawReadU8(child + TI_OFF_VALID_INHERIT_NUM)), 1u64)
    checkEqU64("subtype ed fixed flag", UInt64(rawReadU8(ed + 4u64)), 1u64)
    checkEqU64("subtype ed updated flag", UInt64(rawReadU8(ed + 5u64)), 7u64)
    checkEqU64("subtype ed interface", rawReadU64(ed + 16u64), itf)
    check("child subtype of base", loaderTypeInfoIsSubType(child, base) == 1u32)
    check("base is not subtype of child", loaderTypeInfoIsSubType(base, child) == 0u32)
    check("child implements interface", loaderTypeInfoIsSubType(child, itf) == 1u32)
    checkEqU64("extension func table", loaderTypeInfoGetMTable(child, itf), funcs)
    checkEqU64("extension outer TI", loaderTypeInfoGetMethodOuterTI(child, itf, 0u64), child)
    rawWriteU64(out, 0u64)
    checkEqU64("combined dispatch table", loaderTypeInfoGetMTableAndOuterTI(child, itf, 0u64, out), funcs)
    checkEqU64("combined dispatch outer", rawReadU64(out), child)
    let _ = sysMunmap(p, 4096u64)
}

func checkTypeName(name: String, tt: UInt64, argSize: UInt32, args: UInt64, out: UInt64, expected: String): Unit {
    let bytes = expected.toArray()
    checkEqU64("${name} measured length", tiNameBuild(tt, argSize, args, 0u64), UInt64(bytes.size))
    rawWriteU8(out + UInt64(bytes.size), 0x7Fu8)
    checkEqU64("${name} written length", tiNameBuild(tt, argSize, args, out), UInt64(bytes.size))
    var same = true
    for (i in 0..bytes.size) {
        same = same && rawReadU8(out + UInt64(i)) == bytes[i]
    }
    check("${name} text", same)
    check("${name} writes nothing past the end", rawReadU8(out + UInt64(bytes.size)) == 0x7Fu8)
}

func testExtensionMeta(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap extension meta page", r.isOk())
    let p = r.valU64()

    // Type names of generic instantiations
    let tt = p
    let args = p + 0x40u64
    let tiA = p + 0x100u64
    let tiB = p + 0x180u64
    let out = p + 0x800u64
    rawWriteU64(tt, putCStr(p + 0x600u64, "std:Map"))
    rawWriteU64(tiA, putCStr(p + 0x610u64, "Int64"))
    rawWriteU64(tiB, putCStr(p + 0x620u64, "p:B"))
    rawWriteU64(args, tiA)
    rawWriteU64(args + 8u64, tiB)
    rawWriteU64(args + 16u64, tiA)
    rawWriteU8(tt + 8u64, 128u8)
    checkTypeName("class name", tt, 2u32, args, out, "std:Map<Int64,p:B>")
    checkTypeName("one argument name", tt, 1u32, args, out, "std:Map<Int64>")
    rawWriteU8(tt + 8u64, 19u8)
    checkTypeName("CFunc name", tt, 3u32, args, out, "(p:B,Int64)->Int64")
    checkTypeName("CFunc name without parameters", tt, 1u32, args, out, "()->Int64")
    rawWriteU8(tt + 8u64, 20u8)
    checkTypeName("VArray name", tt, 1050u32, args, out, "std:Map<Int64,1050>")
    checkTypeName("empty VArray name", tt, 0u32, args, out, "std:Map<Int64,0>")
    checkTypeName("longest VArray name", tt, 4294967295u32, args, out, "std:Map<Int64,4294967295>")

    // Extension type arguments
    let slot = p + 0x80u64
    rawWriteU64(tiA + 48u64, args)
    rawWriteU8(tiA + 29u64, 3u8)
    rawWriteU8(tiA + 8u64, 128u8)
    check("class extension argument count", extGenericArgs(tiA, slot) == 3u32)
    checkEqU64("class extension arguments", rawReadU64(slot), args)
    for (kind in [18u8, 130u8]) {
        rawWriteU8(tiA + 8u64, kind)
        check("component extension argument count ${kind}", extGenericArgs(tiA, slot) == 1u32)
        checkEqU64("component extension arguments ${kind}", rawReadU64(slot), tiA + 64u64)
    }

    // Package name relations
    let a = p + 0x700u64
    let b = p + 0x740u64
    let roots = [("std.a:X", "std.b:Y", true), ("std:X", "std.b:Y", true), ("std.b:Y", "std:X", true),
        ("stda:X", "std:X", false), ("std", "std", false), ("", "std:X", false), ("a:X", "b:X", false)]
    for ((lhs, rhs, expected) in roots) {
        check("same root ${lhs} ${rhs}", (extSameRootPackage(putCStr(a, lhs), putCStr(b, rhs)) != 0u32) == expected)
    }
    let subs = [("std", "std.a", true), ("std", "std", false), ("std", "stda", false), ("std.a", "std", false)]
    for ((parent, child, expected) in subs) {
        check("sub package ${parent} ${child}",
            (pkgIsSubPackage(putCStr(a, parent), putCStr(b, child)) != 0u32) == expected)
    }

    // Table walking
    rawWriteU32(slot, 0xFFFF_FFF0u32)
    checkEqU64("backward relative reference", extRelativeRef(slot), slot - 16u64)
    rawWriteU32(slot, 0x20u32)
    checkEqU64("forward relative reference", extRelativeRef(slot), slot + 0x20u64)
    for ((size, step) in [(16u32, 16u64), (17u32, 32u64), (40u32, 48u64)]) {
        rawWriteU32(slot + 12u64, size)
        checkEqU64("next TypeExt after size ${size}", typeExtNext(slot, slot + 48u64), slot + step)
        checkEqU64("last TypeExt of size ${size}", typeExtNext(slot, slot + step), slot + step)
        checkEqU64("last unpadded TypeExt of size ${size}", typeExtNext(slot, slot + UInt64(size)), slot + UInt64(size))
        checkEqU64("TypeExt of size ${size} past the table end", typeExtNext(slot, slot + UInt64(size) - 1u64), 0u64)
    }
    // No valid step: `size` below the header size, or `size + 15` overflowing 32 bits.
    for (size in [0u32, 1u32, 12u32, 15u32, 0xFFFF_FFF1u32, 0xFFFF_FFFFu32]) {
        rawWriteU32(slot + 12u64, size)
        checkEqU64("invalid TypeExt size ${size}", typeExtNext(slot, UInt64.Max), 0u64)
    }
    rawWriteU32(slot + 12u64, 0xFFFF_FFF0u32)
    checkEqU64("largest TypeExt size", typeExtNext(slot, UInt64.Max), slot + 0xFFFF_FFF0u64)
    checkEqU64("largest TypeExt size out of bounds", typeExtNext(slot, slot + 48u64), 0u64)
    rawWriteU32(slot + 12u64, 16u32)
    checkEqU64("truncated TypeExt header", typeExtNext(slot, slot + 15u64), 0u64)
    checkEqU64("TypeExt at the table end", typeExtNext(slot, slot), 0u64)
    checkEqU64("TypeExt after the table end", typeExtNext(slot, slot - 16u64), 0u64)

    // Version stability: `stable` is 1.2.3
    let self = p + 0x200u64
    let ver = p + 0x300u64
    rawWriteU64(self + 72u64, 1u64)
    rawWriteU64(self + 80u64, 2u64)
    rawWriteU64(self + 88u64, 3u64)
    let versions = [(1u64, 2u64, 2u64, true), (1u64, 1u64, 9u64, true), (1u64, 2u64, 3u64, false),
        (1u64, 3u64, 0u64, false), (2u64, 0u64, 0u64, false), (0u64, 1u64, 0u64, true)]
    for ((major, minor, patch, expected) in versions) {
        rawWriteU64(ver, major)
        rawWriteU64(ver + 8u64, minor)
        rawWriteU64(ver + 16u64, patch)
        check("unstable ${major}.${minor}.${patch}", (semverIsUnstable(self, ver) != 0u32) == expected)
    }

    // Enums: `en` is the enum type, `info` its EnumInfo, `ctor` the only constructor's type
    let en = p + 0x400u64
    let info = p + 0x480u64
    let ctor = p + 0x500u64
    let ctors = p + 0x580u64
    let fields = p + 0x5A0u64
    rawWriteU8(en + 8u64, 23u8)
    omTypeSetEnumDebugInfo(en, info)
    checkEqU64("SetEnumDebugInfo", rawReadU64(en + 88u64), info)
    putRef(info, ctors)
    rawWriteU32(info + 12u64, 1u32)
    rawWriteU64(ctors + 8u64, ctor)
    rawWriteU32(info + 8u64, 0x2000u32)
    check("zero-sized enum", omTypeIsZeroSizedEnum(en) == 1u32)
    check("KIND0 enum is not option-like", omTypeIsOptionLikeRefEnum(en) == 0u32)
    rawWriteU32(ctor + 12u64, 8u32)
    check("enum with a sized constructor", omTypeIsZeroSizedEnum(en) == 0u32)
    rawWriteU32(info + 8u64, 0x8000u32)
    rawWriteU64(en + 56u64, fields)
    rawWriteU64(fields, tiB)
    rawWriteU8(tiB + 8u64, 128u8)
    check("option-like reference enum", omTypeIsOptionLikeRefEnum(en) == 1u32)
    check("KIND2 enum is not zero-sized", omTypeIsZeroSizedEnum(en) == 0u32)
    rawWriteU8(tiB + 8u64, 2u8)
    check("option-like value enum", omTypeIsOptionLikeRefEnum(en) == 0u32)
    check("non-enum", omTypeIsOptionLikeRefEnum(tiB) == 0u32 && omTypeIsZeroSizedEnum(tiB) == 0u32)
    let _ = sysMunmap(p, 4096u64)
}

// Self-relative references may point backwards.
@OverflowWrapping
func setRef(field: UInt64, target: UInt64): Unit {
    rawWriteU64(field, target - field)
}

@OverflowWrapping
func ref(field: UInt64): UInt64 {
    return rawReadU64(field) + field
}

func testTypeLayout(): Unit {
    let r = sysMmap(0u64, 8192u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap type layout pages", r.isOk())
    let p = r.valU64()
    func newType(slot: UInt64, kind: UInt8, size: UInt32, align: UInt8): UInt64 {
        let ti = p + slot * 96u64
        rawWriteU8(ti + 8u64, kind)
        rawWriteU32(ti + 12u64, size)
        rawWriteU8(ti + 28u64, align)
        rawWriteU64(ti + 32u64, p + 0x1000u64 + slot * 64u64)
        rawWriteU64(ti + 56u64, p + 0x1800u64 + slot * 64u64)
        return ti
    }
    let state = p + 0xF00u64
    let args = p + 0xF20u64
    let bits = p + 0xF80u64
    func layout(ti: UInt64, fields: Array<UInt64>): UInt64 {
        rawWriteU8(ti + 10u64, UInt8(fields.size))
        rawWriteU64(state, 0x1_0000_0000u64)
        rawWriteU32(state + 8u64, 0u32)
        for (i in 0..fields.size) {
            rawWriteU64(args + UInt64(i) * 8u64, fields[i])
        }
        let err = tiLayoutArgs(state, ti, UInt32(fields.size), args)
        if (err == 0u64) {
            tiLayoutFinish(state, ti, 160u32)
        }
        return err
    }
    func u32At(addr: UInt64): UInt64 { rawReadU64(addr) & 0xFFFF_FFFFu64 }
    func offsetOf(ti: UInt64, i: UInt64): UInt64 { u32At(rawReadU64(ti + 32u64) + i * 4u64) }

    let unit = newType(0u64, 1u8, 0u32, 1u8)
    let u8t = newType(1u64, 4u8, 1u32, 1u8)
    let u16t = newType(2u64, 5u8, 2u32, 2u8)
    let i64t = newType(3u64, 12u8, 8u32, 8u8)
    let cls = newType(4u64, 128u8, 40u32, 8u8)
    let bad = newType(5u64, 255u8, 8u32, 8u8)
    for ((name, ti, size) in [("unit", unit, 0u64), ("UInt8", u8t, 1u64), ("Int64", i64t, 8u64), ("class", cls, 8u64),
        ("generic", bad, 0x8000_0000_0000_00FFu64)]) {
        checkEqU64("size of ${name}", tiTypeSize(ti), size)
    }

    // struct { UInt8; Unit; class; UInt16 }
    let st = newType(6u64, 22u8, 0u32, 1u8)
    checkEqU64("struct layout", layout(st, [u8t, unit, cls, u16t]), 0u64)
    for ((i, off) in [(0u64, 0u64), (2u64, 8u64), (3u64, 16u64)]) {
        checkEqU64("struct field ${i} offset", offsetOf(st, i), off)
    }
    checkEqU64("struct field type", rawReadU64(rawReadU64(st + 56u64) + 16u64), cls)
    checkEqU64("struct instance size", u32At(st + 12u64), 24u64)
    check("struct align and reference flag", rawReadU8(st + 28u64) == 8u8 && rawReadU8(st + 9u64) == 1u8)
    checkEqU64("struct size from fields", tiTypeSize(st), 24u64)

    // struct { UInt8; UInt16 } has no reference
    let plain = newType(7u64, 22u8, 0u32, 1u8)
    checkEqU64("plain layout", layout(plain, [u8t, u16t]), 0u64)
    check("plain struct", u32At(plain + 12u64) == 4u64 && rawReadU8(plain + 28u64) == 2u8 && rawReadU8(plain + 9u64) == 0u8)
    checkEqU64("plain bitmap", tiGcTibBuild(plain, bits), 0u64)
    check("plain bitmap is empty", rawReadU8(bits) == 0u8)

    // VArray<struct, 3>
    let varr = newType(8u64, 20u8, 72u32, 8u8)
    rawWriteU8(varr + 10u64, 3u8)
    rawWriteU64(varr + 64u64, st)
    checkEqU64("VArray size", tiTypeSize(varr), 72u64)

    // class { UInt8; VArray<struct, 3>; class; struct }: references in slots 2, 5, 8, 10 and 12
    let obj = newType(9u64, 128u8, 0u32, 0u8)
    checkEqU64("class layout", layout(obj, [u8t, varr, cls, st]), 0u64)
    check("class offsets", offsetOf(obj, 1u64) == 8u64 && offsetOf(obj, 2u64) == 80u64 && offsetOf(obj, 3u64) == 88u64)
    check("class size and align", u32At(obj + 12u64) == 112u64 && rawReadU8(obj + 28u64) == 8u8)
    check("bitmap slots", tiGcTibSlots(obj) == 14u32)
    rawWriteU64(bits, 0xFFFF_FFFFu64)
    checkEqU64("class bitmap result", tiGcTibBuild(obj, bits), 0u64)
    checkEqU64("class bitmap", rawReadU64(bits), 0xFFFF_1524u64)
    rawWriteU32(obj + 12u64, 24u32)
    checkEqU64("reference outside the bitmap", tiGcTibBuild(obj, bits), 0x8000_0000_0000_0100u64)

    // Enums and sync classes
    let en = newType(10u64, 23u8, 1u32, 1u8)
    checkEqU64("enum without fields", tiTypeSize(en), 1u64)
    rawWriteU8(obj + 9u64, 0x08u8)
    checkEqU64("sync class layout", layout(obj, [cls]), 0u64)
    checkEqU64("sync class size", u32At(obj + 12u64), 160u64)
    checkEqU64("unexpected field kind", layout(plain, [u8t, bad]), 0x8000_0000_0000_00FFu64)

    // Generic keys
    rawWriteU32(args, 7u32)
    rawWriteU32(args + 4u64, 9u32)
    rawWriteU32(args + 8u64, 7u32)
    rawWriteU32(args + 12u64, 10u32)
    check("key hash without arguments", tiKeyHash(5u32, args, 0u32) == 36u32)
    check("key hash", tiKeyHash(5u32, args, 2u32) == (36u32 * 31u32 + 7u32) * 31u32 + 9u32)
    check("key ids", tiKeyIdsEqual(args, args + 8u64, 1u32) == 1u32 && tiKeyIdsEqual(args, args + 8u64, 2u32) == 0u32)

    // Layout copy keeps name, kind, UUID, type arguments and method table
    let dst = newType(11u64, 128u8, 0u32, 0u8)
    rawWriteU32(dst + 24u64, 77u32)
    rawWriteU64(obj + 16u64, 0x1234u64)
    rawWriteU64(obj + 64u64, cls)
    rawWriteU32(obj + 24u64, 88u32)
    tiCopyLayoutExceptUuid(0u64, dst, obj)
    for (off in [32u64, 56u64, 16u64, 64u64]) {
        checkEqU64("layout copy at ${off}", rawReadU64(dst + off), rawReadU64(obj + off))
    }
    check("layout copy scalars", u32At(dst + 12u64) == 160u64 && rawReadU8(dst + 28u64) == 8u8 &&
        rawReadU8(dst + 10u64) == 1u8 && rawReadU8(dst + 9u64) == 0x09u8 && u32At(dst + 24u64) == 77u64)

    // Method and parameter copy
    let mi = p + 0x1C00u64
    let copy = p + 0x1D00u64
    let pis = p + 0x1E00u64
    let infos = p + 0x1F00u64
    setRef(mi, p + 0x10u64)
    rawWriteU32(mi + 8u64, 0x55u32)
    rawWriteU8(mi + 12u64, 2u8)
    rawWriteU64(mi + 24u64, i64t)
    setRef(mi + 48u64, pis)
    setRef(mi + 56u64, p + 0x20u64)
    for (i in 0u64..2u64) {
        setRef(pis + i * 32u64, p + 0x30u64 + i)
        rawWriteU64(pis + i * 32u64 + 16u64, u8t + i)
    }
    tiMethodInfoCopy(copy, mi, cls)
    tiParameterInfosCopy(copy, mi, infos)
    check("method copy", ref(copy) == p + 0x10u64 && u32At(copy + 8u64) == 0x55u64 && rawReadU64(copy + 24u64) == i64t &&
        rawReadU64(copy + 40u64) == cls && ref(copy + 48u64) == infos && ref(copy + 56u64) == p + 0x20u64)
    for (i in 0u64..2u64) {
        check("parameter copy ${i}", ref(infos + i * 32u64) == p + 0x30u64 + i && rawReadU64(infos + i * 32u64 + 16u64) == u8t + i)
    }
    let _ = sysMunmap(p, 8192u64)
}

func testCjFileAccess(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap CJFile page", r.isOk())
    let self = r.valU64()
    let meta = self + 448u64
    for (i in 0u64..12u64) {
        rawWriteU32(meta + i * 16u64, UInt32(100u64 + i))
        rawWriteU64(meta + i * 16u64 + 8u64, 1000u64 + i)
    }
    // `packageInfoTbl` and `typeExtTbl` follow the 4-byte GC flags and are not 16-byte spaced
    rawWriteU32(meta + 152u64, 209u32)
    rawWriteU64(meta + 160u64, 2009u64)
    rawWriteU32(meta + 184u64, 211u32)
    rawWriteU64(meta + 192u64, 2011u64)
    for ((name, base, size, wantBase, wantSize) in [
        ("TypeInfo", cjFileTypeInfoBase(self), cjFileTypeInfoSize(self), 1001u64, 101u32),
        ("ExtensionData", cjFileExtensionDataBase(self), cjFileExtensionDataSize(self), 1005u64, 105u32),
        ("InnerTypeExtensions", cjFileInnerTypeExtensionsBase(self), cjFileInnerTypeExtensionsSize(self), 1006u64, 106u32),
        ("OuterTypeExtensions", cjFileOuterTypeExtensionsBase(self), cjFileOuterTypeExtensionsSize(self), 1007u64, 107u32),
        ("StaticGI", cjFileStaticGIBase(self), cjFileStaticGISize(self), 1008u64, 108u32),
        ("PackageInfo", cjFilePackageInfoBase(self), cjFilePackageInfoSize(self), 2009u64, 209u32),
        ("TypeExt", cjFileTypeExtBase(self), cjFileTypeExtSize(self), 2011u64, 211u32)]) {
        checkEqU64("CJFile ${name} base", base, wantBase)
        check("CJFile ${name} size", size == wantSize)
    }
    let table = self + 0x800u64
    let out = self + 0x900u64
    rawWriteU32(meta + 48u64, 24u32)
    rawWriteU64(meta + 56u64, table)
    rawWriteU64(table, 11u64)
    rawWriteU64(table + 8u64, 12u64)
    check("global init stops at null", cjFileGlobalInitCount(meta) == 3u32 && cjFileGlobalInitCopy(meta, out) == 2u32)
    rawWriteU64(table + 16u64, 13u64)
    check("global init copy", cjFileGlobalInitCopy(meta, out) == 3u32 && rawReadU64(out + 16u64) == 13u64)
    for ((cur, flag, undef, off, want) in [(0u32, 0u32, 0u32, 1u32, 1u32), (0u32, 1u32, 0u32, 1u32, 2u32),
        (2u32, 1u32, 0u32, 1u32, 2u32), (1u32, 1u32, 0u32, 1u32, 0xFFFF_FFFFu32), (2u32, 0u32, 2u32, 0u32, 0u32),
        (1u32, 0u32, 2u32, 0u32, 0xFFFF_FFFFu32)]) {
        check("merge config ${cur} ${flag} ${undef}", cjFileMergeConfig(cur, flag, undef, off) == want)
    }
    let _ = sysMunmap(self, 4096u64)
}

// Field and value record layout of the reflection object model
func testFieldInfo(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap field info page", r.isOk())
    let ti = r.valU64()
    let field = ti + 0x100u64
    let offsets = ti + 0x200u64
    let types = ti + 0x300u64
    rawWriteU8(ti + 10u64, 2u8)
    rawWriteU64(ti + 32u64, offsets)
    rawWriteU64(ti + 56u64, types)
    for ((offset, index) in [(0u32, 0u32), (24u32, 1u32)]) {
        rawWriteU32(offsets + UInt64(index) * 4u64, offset)
        rawWriteU64(types + UInt64(index) * 8u64, 0x1000u64 + UInt64(index))
        rawWriteU32(field + 4u64, index)
        checkEqU64("offset of field ${index}", fiFieldOffset(field, ti), UInt64(offset))
        checkEqU64("type of field ${index}", fiFieldType(field, ti), 0x1000u64 + UInt64(index))
    }
    for (index in [2u32, 0xFFFF_FFFFu32]) {
        rawWriteU32(field + 4u64, index)
        checkEqU64("offset of missing field ${index}", fiFieldOffset(field, ti), UInt64.Max)
        checkEqU64("type of missing field ${index}", fiFieldType(field, ti), 0u64)
    }

    // (kind, storage, value record): references, primitives, VArray, tuple, struct, enum, unknown
    let kinds = [(128u8, 0u32, false), (132u8, 0u32, false), (136u8, 0u32, false), (254u8, 0u32, false),
        (255u8, 0u32, false), (0u8, 2u32, false), (12u8, 2u32, false), (19u8, 2u32, false), (20u8, 3u32, true),
        (21u8, 1u32, true), (22u8, 1u32, true), (23u8, 1u32, false), (24u8, 4u32, false), (127u8, 4u32, false)]
    rawWriteU32(ti + 12u64, 13u32)
    for ((kind, storage, isRecord) in kinds) {
        rawWriteU8(ti + 8u64, kind)
        checkEqU64("storage of kind ${kind}", UInt64(fiValueKind(ti)), UInt64(storage))
        checkEqU64("value record of kind ${kind}", UInt64(miValueRecordSize(ti)), if (isRecord) { 13u64 } else { 0u64 })
    }
    for ((size, box) in [(0u32, 8u64), (1u32, 16u64), (8u32, 16u64), (9u32, 24u64), (24u32, 32u64)]) {
        rawWriteU32(ti + 12u64, size)
        checkEqU64("box of ${size} bytes", UInt64(fiBoxSize(ti)), box)
    }

    // Enum constructor types without enum metadata are zero-sized exactly when their instances are.
    for ((kind, size, index) in [(22u8, 8u32, 3u64), (23u8, 0u32, 3u64), (23u8, 8u32, 4u64), (132u8, 8u32, 4u64)]) {
        rawWriteU8(ti + 8u64, kind)
        rawWriteU32(ti + 12u64, size)
        checkEqU64("argument field of kind ${kind} size ${size}", fiArgFieldIndex(ti, 3u64), index)
    }

    let views = [(0u64, 0u64, 0u64, true), (0u64, 4u64, 4u64, true), (4u64, 0u64, 4u64, true), (3u64, 2u64, 4u64, false),
        (5u64, 0u64, 4u64, false), (1u64, UInt64.Max, 4u64, false), (UInt64.Max, 2u64, 4u64, false)]
    for ((start, length, total, valid) in views) {
        check("array view ${start} ${length} ${total}", (miArrayViewInBounds(start, length, total) != 0u32) == valid)
    }
    for ((size, footprint) in [(0u64, 0u64), (1u64, 16u64), (16u64, 16u64), (17u64, 32u64),
        (UInt64.Max - 15u64, UInt64.Max - 15u64), (UInt64.Max - 14u64, UInt64.Max), (UInt64.Max, UInt64.Max)]) {
        checkEqU64("value record footprint ${size}", miValueRecordFootprint(size), footprint)
    }

    // Receivers: (type kind, generic, enum kind modifier, first field kind, unknown size, known layout, value record)
    let info = ti + 0x400u64
    let ctor = ti + 0x500u64
    let first = ti + 0x600u64
    rawWriteU64(ti + 88u64, info)
    rawWriteU64(types, first)
    rawWriteU64(info, ctor - info)
    rawWriteU32(info + 12u64, 2u32)
    let receivers = [(22u8, 0u8, 0u32, 2u8, 0u32, false, true), (22u8, 1u8, 0u32, 2u8, 1u32, false, false),
        (128u8, 0u8, 0u32, 2u8, 0u32, false, false), (23u8, 0u8, 0x2000u32, 2u8, 0u32, true, false),
        (23u8, 1u8, 0x2000u32, 2u8, 0u32, true, false), (23u8, 0u8, 0x4000u32, 2u8, 0u32, true, false),
        (23u8, 0u8, 0x8000u32, 2u8, 0u32, true, true), (23u8, 0u8, 0x8000u32, 128u8, 0u32, true, false),
        (23u8, 0u8, 0x10000u32, 2u8, 0u32, true, true), (23u8, 1u8, 0x10000u32, 2u8, 0u32, false, false),
        (132u8, 0u8, 0x10000u32, 2u8, 0u32, true, true), (23u8, 0u8, 0x10000u32, 2u8, 1u32, false, false)]
    for ((kind, generic, modifier, field0, unknown, known, value) in receivers) {
        rawWriteU8(ti + 8u64, kind)
        rawWriteU8(ti + 29u64, generic)
        rawWriteU32(info + 8u64, modifier)
        rawWriteU8(first + 8u64, field0)
        let name = "receiver kind ${kind} generic ${generic} modifier ${modifier} field ${field0} unknown ${unknown}"
        check("${name}: known enum", (miKnownEnumReceiver(ti, unknown) != 0u32) == known)
        check("${name}: value", (miPassesValueReceiver(ti, unknown) != 0u32) == value)
    }

    for ((kind, isObject) in [(128u8, true), (129u8, false), (130u8, false), (131u8, true), (132u8, true), (133u8, true),
        (134u8, true), (135u8, true), (136u8, true), (137u8, false), (254u8, false), (255u8, false), (0u8, false),
        (22u8, false), (23u8, false)]) {
        rawWriteU8(ti + 8u64, kind)
        check("object kind ${kind}", (omTypeIsObject(ti) != 0u32) == isObject)
    }
    rawWriteU64(first, UInt64.Max)
    checkEqU64("initialized object", omObjectInit(first, 0xFFFF_1234_5678_9AB8u64), first)
    checkEqU64("object header", rawReadU64(first), 0x1234_5678_9AB8u64)
    let _ = sysMunmap(ti, 4096u64)
}

main(): Int64 {
    testHeaderValidationAndGcFlags()
    testReflectMetadataDecoders()
    testObjectModelAccessors()
    testTypeInfoSubtypeAndDispatchLeaves()
    testTypeInfoFastMap()
    testCjFileMetaLoad()
    testExtensionMeta()
    testTypeLayout()
    testFieldInfo()
    testCjFileAccess()
    testLiveSelfImageAndOracle()
    println("[rt_loader_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
