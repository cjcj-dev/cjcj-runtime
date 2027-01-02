// Comprehensive Unit & Live-ELF Integration Test Suite for `rt_loader`
// (`cj_file_header.cj`, `func_desc.cj`, `image_registry.cj`, `elf_image.cj`, `type_info.cj`,
// `object_model.cj`, `type_layout.cj`, `cj_file_access.cj`) via Direct Pure-Cangjie ABI.

package rt_loader_test

import rt_loader.*
import rt_asm.asmCallFn3
import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}
import rt_sys.{sysClockMonotonicNanos, KernelTimespec, sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}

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
    checkEqU64("FindFuncStart after unload == 0", loaderFindFuncStart(firstPC), 0u64)
    check("IsStaticTypeInfo after unload == false", !loaderIsStaticTypeInfo(foundTi))
    check("double unload returns false", !loaderUnregisterImage(symHdr))
    check("reload after cached miss", loaderRegisterImage(symHdr) >= 0)
    let (start, desc) = loaderFindFunc(firstPC)
    checkEqU64("reloaded start", start, firstPC)
    checkEqU64("reloaded descriptor", desc, firstDesc)
    check("unload reloaded image", loaderUnregisterImage(symHdr))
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
    let samePackages = [("std.a:X", "std.a:Y", true), ("std:X", "std:Y", true), ("std.a:X", "std.b:Y", false),
        ("std:X", "std.b:Y", false), ("std.b:Y", "std:X", false), ("std.a:X", "std.a.b:Y", false),
        ("stda:X", "std:X", false), ("std", "std", false), ("", "std:X", false), ("a:X", "b:X", false)]
    for ((lhs, rhs, expected) in samePackages) {
        check("same package ${lhs} ${rhs}", (extSameRootPackage(putCStr(a, lhs), putCStr(b, rhs)) != 0u32) == expected)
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

    // The 16-bit field count wraps to one, but the following reference
    // must still be marked after all 65537 bytes and alignment padding.
    let large = newType(13u64, 20u8, 65537u32, 1u8)
    rawWriteU8(large + 10u64, 1u8)
    rawWriteU64(large + 64u64, u8t)
    let outer = newType(14u64, 22u8, 0u32, 1u8)
    checkEqU64("large VArray size", tiTypeSize(large), 65537u64)
    checkEqU64("large VArray layout", layout(outer, [large, cls]), 0u64)
    checkEqU64("reference after large VArray", offsetOf(outer, 1u64), 65544u64)
    let bitmap = p + 0x800u64
    checkEqU64("large VArray bitmap", tiGcTibBuild(outer, bitmap), 0u64)
    check("only trailing reference marked", rawReadU8(bitmap) == 0u8 && rawReadU8(bitmap + 1024u64) == 2u8)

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
        // Temporary enums use a reference receiver regardless of the template modifier.
        (132u8, 0u8, 0x10000u32, 2u8, 0u32, true, false), (132u8, 0u8, 0x8000u32, 2u8, 0u32, true, false),
        (23u8, 0u8, 0x10000u32, 2u8, 1u32, false, false)]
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

// ============================================================================
// Pure-Cangjie Test Hooks & Callbacks for Loader / Reflection Suite
// ============================================================================

var g_testBumpBase: UInt64 = 0u64
var g_testBumpPos: UInt64 = 0u64
var g_testPinEnterCount: UInt64 = 0u64
var g_testPinExitCount: UInt64 = 0u64
var g_testLastPinArr: UInt64 = 0u64
var g_testInitCalls: UInt64 = 0u64
var g_testInitFailFlag: UInt64 = 0u64
var g_testRetainerCalls: UInt64 = 0u64
var g_testAbortCaptured: UInt64 = 0u64
var g_testAbortPacked: UInt64 = 0u64
var g_testLogicalTid: UInt64 = 0u64
var g_testDlopenHandle: UInt64 = 0x7777_0001u64
var g_testDlcloseCount: UInt64 = 0u64
var g_testThrowCount: UInt64 = 0u64
var g_testFieldTiToReturn: UInt64 = 0u64
var g_testSuperTiToReturn: UInt64 = 0u64
var g_testWhereResult: UInt64 = 1u64
var g_testDynItfCalls: UInt64 = 0u64
var g_testDynItfResult: UInt64 = 0u64
var g_testOuterTiResult: UInt64 = 0u64

var g_moveSource = 0u64

@C
func testAllocObjectHook(ti: UInt64, size: UInt64, _: UInt64): UInt64 {
    // Model evacuation during allocation by poisoning an unprotected source.
    if (g_moveSource != 0u64 && g_testPinEnterCount == g_testPinExitCount) {
        rawWriteU64(g_moveSource + 8u64, 0u64)
    }
    let req = (size + 7u64) & !7u64
    let addr = g_testBumpPos
    g_testBumpPos = g_testBumpPos + req
    var i = 0u64
    while (i < req) {
        rawWriteU8(addr + i, 0u8)
        i = i + 1u64
    }
    rawWriteU64(addr, ti & 0x0000_FFFF_FFFF_FFFFu64)
    return addr
}

@C
func testAllocArrayHook(rawArrayTi: UInt64, elemCnt: UInt64, elemBytes: UInt64): UInt64 {
    let total = ((16u64 + elemCnt * elemBytes) + 7u64) & !7u64
    let addr = g_testBumpPos
    g_testBumpPos = g_testBumpPos + total
    var i = 0u64
    while (i < total) {
        rawWriteU8(addr + i, 0u8)
        i = i + 1u64
    }
    rawWriteU64(addr, rawArrayTi & 0x0000_FFFF_FFFF_FFFFu64)
    rawWriteU64(addr + 8u64, elemCnt)
    return addr
}

// The isolated loader has no rt_api or bound collector.
@C
public func rtLoaderPin(arr: UInt64, enterFlag: UInt64, _: UInt64): UInt64 {
    if (unsafe { testIsHeapAddrHook(arr, 0u64, 0u64) } == 0u64) { return 0u64 }
    return unsafe { testPinArrayHook(arr, enterFlag, 0u64) }
}

@C
func testPinArrayHook(arr: UInt64, enterFlag: UInt64, _: UInt64): UInt64 {
    g_testLastPinArr = arr
    if (enterFlag != 0u64) {
        g_testPinEnterCount = g_testPinEnterCount + 1u64
    } else {
        g_testPinExitCount = g_testPinExitCount + 1u64
    }
    return 0u64
}

@C
func testIsHeapAddrHook(addr: UInt64, _: UInt64, _: UInt64): UInt64 {
    if (g_testBumpBase != 0u64 && addr >= g_testBumpBase && addr < g_testBumpBase + 65536u64) {
        return 1u64
    }
    return 0u64
}

@C
func testGlobalInitFn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_testInitCalls = g_testInitCalls + 1u64
    return g_testInitFailFlag
}

@C
func testRetainerCb(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_testRetainerCalls = g_testRetainerCalls + 1u64
    return 0u64
}

@C
func testAbortHook(pkg: UInt64, unit: UInt64, packed: UInt64): UInt64 {
    g_testAbortCaptured = pkg ^ unit
    g_testAbortPacked = packed
    return 0xAB01u64
}

@C
func testCurrentThreadHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return g_testLogicalTid
}

@C
func testDlopenHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return g_testDlopenHandle
}

@C
func testDlcloseHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_testDlcloseCount = g_testDlcloseCount + 1u64
    return 0u64
}

@C
func testThrowHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_testThrowCount = g_testThrowCount + 1u64
    return 0u64
}

@C
func testFormatBackendHook(scratch: UInt64, _: UInt64, _: UInt64): UInt64 {
    return scratch + 0x42u64
}

@C
func testFieldFn(_: UInt64, args: UInt64, _: UInt64): UInt64 {
    if (g_testFieldTiToReturn != 0u64) {
        return g_testFieldTiToReturn
    }
    return rawReadU64(args)
}

@C
func testSuperFn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return g_testSuperTiToReturn
}

var g_whereReaders = 0u64

@C
func testWhereFn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    // REG_OFF_TI_MGR and TIM_OFF_READERS. Purge waits on this count before dlclose.
    g_whereReaders = rawReadU64(rawReadU64(loaderRegistry() + 64u64) + 152u64)
    return g_testWhereResult
}

@C
func testDynItfFn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_testDynItfCalls += 1u64
    return g_testDynItfResult
}

@C
func testOuterTiFn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return g_testOuterTiResult
}

@C
func testAnnotFn(sretBuf: UInt64, _: UInt64, _: UInt64): UInt64 {
    rawWriteU64(sretBuf, 0x1122334455667788u64)
    rawWriteU64(sretBuf + 8u64, 0u64)
    rawWriteU64(sretBuf + 16u64, 3u64)
    return 0u64
}

func writeCStr(addr: UInt64, s: String): Unit {
    let bytes = s.toArray()
    var i: Int64 = 0
    while (i < bytes.size) {
        rawWriteU8(addr + UInt64(i), bytes[i])
        i = i + 1
    }
    rawWriteU8(addr + UInt64(bytes.size), 0u8)
}

func readCStr(addr: UInt64): String {
    if (addr == 0u64) {
        return ""
    }
    let sb = StringBuilder()
    var i = 0u64
    while (i < 512u64) {
        let c = rawReadU8(addr + i)
        if (c == 0u8) {
            break
        }
        sb.append(Rune(UInt32(c)))
        i = i + 1u64
    }
    return sb.toString()
}

func fnAddrOf(f: CFunc<(UInt64, UInt64, UInt64) -> UInt64>): UInt64 {
    return UInt64(CPointer<Unit>(f).toUIntNative())
}

var expectedTable = 0u64
var rootVisits = 0u64

@C
func testVisitRoots(table: UInt64, count: UInt64, context: UInt64): UInt64 {
    if (table == expectedTable && count == 2u64 && rawReadU64(table) == table + 16u64 &&
        rawReadU64(table + 8u64) == table + 24u64) {
        rootVisits += context + 1u64
    }
    return 0u64
}

func testImageFormatAbstraction(): Unit {
    let r = sysMmap(0u64, 8192u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap image format page", r.isOk())
    let page = r.valU64()

    // Format detection: ELF64, Mach-O 64 LE/BE, PE32+, unknown
    check("detect null/short unknown", loaderDetectImageFormat(0u64, 64u64) == IMAGE_FORMAT_UNKNOWN &&
        loaderDetectImageFormat(page, 16u64) == IMAGE_FORMAT_UNKNOWN)
    rawWriteU32(page, 0x464C457Fu32)
    check("detect ELF64", loaderDetectImageFormat(page, 64u64) == IMAGE_FORMAT_ELF64)
    rawWriteU32(page, 0xFEEDFACFu32)
    check("detect Mach-O 64 LE", loaderDetectImageFormat(page, 64u64) == IMAGE_FORMAT_MACHO64)
    rawWriteU32(page, 0xCFFAEDFEu32)
    check("detect Mach-O 64 BE", loaderDetectImageFormat(page, 64u64) == IMAGE_FORMAT_MACHO64)
    rawWriteU32(page, 0x00005A4Du32)
    rawWriteU32(page + 60u64, 128u32)
    rawWriteU32(page + 128u64, 0x00004550u32)
    check("detect PE32+", loaderDetectImageFormat(page, 256u64) == IMAGE_FORMAT_PE32PLUS)

    // Register format backend callback and dispatch through `loaderLocateMainMetadataHeader`.
    let _ = loaderRegisterFormatBackend(IMAGE_FORMAT_MACHO64, fnAddrOf(testFormatBackendHook))
    checkEqU64("macho format backend dispatch", loaderLocateMainMetadataHeader(IMAGE_FORMAT_MACHO64, page), page + 0x42u64)
    let _ = loaderRegisterFormatBackend(IMAGE_FORMAT_MACHO64, 0u64)

    // Format-agnostic `ParsedImageDesc` registration (Mach-O 64 synthetic header).
    let hdr = page + 1024u64
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    // Two NativeSlot* entries in CJFileHeaderV2.tables[6].
    expectedTable = page + 3000u64
    rawWriteU64(hdr + 128u64, expectedTable)
    rawWriteU64(hdr + 136u64, expectedTable + 16u64)
    rawWriteU64(expectedTable, expectedTable + 16u64)
    rawWriteU64(expectedTable + 8u64, expectedTable + 24u64)
    var desc = cjFileDescFromHeader(hdr, IMAGE_FORMAT_MACHO64, page, 0x1000u64)
    desc.codeBegin = page + 4096u64
    desc.codeEnd = page + 4608u64
    let idx = loaderRegisterImageDesc(desc)
    check("register Mach-O ParsedImageDesc", idx >= 0)
    let slot = loaderImageSlot(hdr)
    checkEqU64("slot format == MACHO64", loaderSlotField(slot, SLOT_OFF_FORMAT), UInt64(IMAGE_FORMAT_MACHO64))
    checkEqU64("slot loadBias == 0x1000", loaderSlotField(slot, SLOT_OFF_LOAD_BIAS), 0x1000u64)
    check("slot contains codeBegin+16", loaderSlotContainsAddr(slot, page + 4112u64))
    check("slot does not contain outside addr", !loaderSlotContainsAddr(slot, page + 5000u64))
    let visit = loaderVisitStaticRootsAddr()
    let visitor = fnAddrOf(testVisitRoots)
    rootVisits = 0u64
    let _ = asmCallFn3(visit, visitor, 4096u64, 1u64)
    checkEqU64("mark registered root table", rootVisits, 4098u64)
    let _ = asmCallFn3(visit, visitor, 4096u64, 0u64)
    checkEqU64("remap registered root table", rootVisits, 8195u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_UNREGISTER_ROOTS, visitor)
    check("unregister synthetic Mach-O desc", loaderUnregisterImage(hdr))
    checkEqU64("unload visits slots before removal", rootVisits, 8196u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_UNREGISTER_ROOTS, 0u64)
    let _ = asmCallFn3(visit, visitor, 4096u64, 1u64)
    checkEqU64("unloaded image skipped", rootVisits, 8196u64)

    // Synthetic ELF64 with `.dynsym` + `.dynstr` -> verify pure-Cangjie `elfFindSymbolAddr`!
    let elfBase = page + 4096u64
    // ELF header (64B): magic, class64, le, e_shoff=64, e_shentsize=64, e_shnum=3, e_shstrndx=2
    rawWriteU32(elfBase, 0x464C457Fu32)
    rawWriteU8(elfBase + 4u64, 2u8)
    rawWriteU8(elfBase + 5u64, 1u8)
    rawWriteU64(elfBase + 40u64, 64u64)     // e_shoff
    rawWriteU8(elfBase + 58u64, 64u8)       // e_shentsize
    rawWriteU8(elfBase + 60u64, 3u8)        // e_shnum
    rawWriteU8(elfBase + 62u64, 2u8)        // e_shstrndx
    // Section 1: SHT_DYNSYM (11) at file offset 256, size 48 (2 syms), sh_link=2, entsize=24
    let sh1 = elfBase + 64u64 + 64u64
    rawWriteU32(sh1 + 4u64, 11u32)
    rawWriteU64(sh1 + 24u64, 256u64)
    rawWriteU64(sh1 + 32u64, 48u64)
    rawWriteU32(sh1 + 40u64, 2u32)
    rawWriteU64(sh1 + 56u64, 24u64)
    // Section 2: strtab at file offset 512, size 64
    let sh2 = elfBase + 64u64 + 128u64
    rawWriteU32(sh2 + 4u64, 3u32)
    rawWriteU64(sh2 + 24u64, 512u64)
    rawWriteU64(sh2 + 32u64, 64u64)
    // Sym 1 (offset 256+24=280): st_name=1 ("cj_entry"), st_shndx=1, st_value=0x2340
    rawWriteU32(elfBase + 280u64, 1u32)
    rawWriteU8(elfBase + 286u64, 1u8)
    rawWriteU64(elfBase + 288u64, 0x2340u64)
    writeCStr(elfBase + 513u64, "cj_entry")
    let symQuery = page + 768u64
    writeCStr(symQuery, "cj_entry")
    var em = ElfMapping()
    em.base = elfBase
    em.size = 1024u64
    checkEqU64("elfFindSymbolAddr hits st_value+bias", elfFindSymbolAddr(em, 0x10000u64, symQuery), 0x12340u64)
    writeCStr(symQuery, "missing_sym")
    checkEqU64("elfFindSymbolAddr misses unknown", elfFindSymbolAddr(em, 0x10000u64, symQuery), 0u64)

    let _ = sysMunmap(page, 8192u64)
}

func testPackageInitStateMachine(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap pkg init page", r.isOk())
    let page = r.valU64()
    let tokSlot = page
    let pkgA = page + 0x100u64
    let unitA = page + 0x110u64
    let pkgB = page + 0x200u64
    let unitB = page + 0x210u64

    // Invalid args -> UNAVAILABLE
    check("pkgInit null token ptr", loaderPackageInitBegin(pkgA, unitA, 0u32, 0u64) == PKG_INIT_UNAVAILABLE)
    check("pkgInit bad phase", loaderPackageInitBegin(pkgA, unitA, 2u32, tokSlot) == PKG_INIT_UNAVAILABLE)

    g_testLogicalTid = 101u64
    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, fnAddrOf(testCurrentThreadHook))

    // Execute -> Reentrant -> Complete -> Ready
    check("pkgInit A execute", loaderPackageInitBegin(pkgA, unitA, 0u32, tokSlot) == PKG_INIT_EXECUTE)
    let tokA = rawReadU64(tokSlot)
    check("pkgInit A non-zero token", tokA != 0u64)
    check("pkgInit A reentrant", loaderPackageInitBegin(pkgA, unitA, 0u32, tokSlot) == PKG_INIT_REENTRANT)
    checkEqU64("pkgInit A complete", loaderPackageInitComplete(tokA), 1u64)
    check("pkgInit A ready after complete", loaderPackageInitBegin(pkgA, unitA, 0u32, tokSlot) == PKG_INIT_READY)

    // Phase 1 is independent of phase 0 -> Fail -> Failed
    check("pkgInit A phase1 execute", loaderPackageInitBegin(pkgA, unitA, 1u32, tokSlot) == PKG_INIT_EXECUTE)
    let tokA1 = rawReadU64(tokSlot)
    check("monotonic tokens", tokA1 > tokA)
    checkEqU64("pkgInit A phase1 fail", loaderPackageInitFail(tokA1, PKG_FAIL_BODY_EXCEPTION), 1u64)
    check("pkgInit A phase1 failed", loaderPackageInitBegin(pkgA, unitA, 1u32, tokSlot) == PKG_INIT_FAILED)

    // OwnerExit fails any active token owned by the exiting logical thread
    check("pkgInit B execute", loaderPackageInitBegin(pkgB, unitB, 0u32, tokSlot) == PKG_INIT_EXECUTE)
    checkEqU64("ownerExit fails 1 active token", loaderPackageInitOwnerExit(), 1u64)
    check("pkgInit B failed after OwnerExit", loaderPackageInitBegin(pkgB, unitB, 0u32, tokSlot) == PKG_INIT_FAILED)

    // Abort hook interception
    g_testAbortCaptured = 0u64
    g_testAbortPacked = 0u64
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ABORT, fnAddrOf(testAbortHook))
    checkEqU64("pkgInitAbort calls hook", loaderPackageInitAbort(pkgA, unitA, 1u32, PKG_INIT_CYCLE), 0xAB01u64)
    checkEqU64("pkgInitAbort captured pkg^unit", g_testAbortCaptured, pkgA ^ unitA)
    checkEqU64("pkgInitAbort captured phase|res", g_testAbortPacked, (1u64 << 32u64) | UInt64(PKG_INIT_CYCLE))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ABORT, 0u64)

    // PreInitializePackage: rejects bad GC flags, accepts valid GC flags
    let hdr = page + 0x400u64
    let gcFlagsAddr = page + 0x700u64
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GC_FLAGS) * 16u64, gcFlagsAddr)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GC_FLAGS) * 16u64 + 8u64, gcFlagsAddr + 4u64)
    g_testThrowCount = 0u64
    let _ = loaderSetRuntimeHook(LOADER_HOOK_THROW_EXCEPTION, fnAddrOf(testThrowHook))
    // Bad flags (all zero) -> triggers throw hook
    let _ = loaderRegisterImage(hdr)
    checkEqU64("PreInit rejects bad gcflags", loaderPreInitializePackage(hdr), 0u64)
    checkEqU64("PreInit invoked throw hook", g_testThrowCount, 1u64)
    let _ = loaderUnregisterImage(hdr)
    // Valid flags -> passes
    rawWriteU8(gcFlagsAddr, 1u8)
    rawWriteU8(gcFlagsAddr + 1u64, 1u8)
    let _ = loaderRegisterImage(hdr)
    checkEqU64("PreInit accepts valid gcflags", loaderPreInitializePackage(hdr), 1u64)
    let _ = loaderUnregisterImage(hdr)

    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_THROW_EXCEPTION, 0u64)
    let _ = sysMunmap(page, 4096u64)
}

// The isolated loader has no installed runtime hooks. As in rtLoaderThread,
// identify the task across sleep and carrier migration during this test.
@C
func testTaskId(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return UInt64(Thread.currentThread.id) + 1u64
}

func testPackageInitConcurrencyAndCycle(): Unit {
    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, fnAddrOf(testTaskId))
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap pkg init concurrency page", r.isOk())
    let page = r.valU64()
    let tokA = page
    let tokB = page + 8u64
    let tokWait = page + 16u64
    let pkgC = page + 0x500u64
    let unitC = page + 0x510u64
    let pkgD = page + 0x600u64
    let unitD = page + 0x610u64
    let pkgE = page + 0x700u64
    let unitE = page + 0x710u64

    // 1. Concurrent waiter blocks until owner calls Complete, then wakes with READY.
    check("pkgInit C execute on main", loaderPackageInitBegin(pkgC, unitC, 0u32, tokA) == PKG_INIT_EXECUTE)
    let fWait = spawn {
        => loaderPackageInitBegin(pkgC, unitC, 0u32, tokWait)
    }
    sleep(Duration.millisecond * 10)
    checkEqU64("pkgInit C complete wakes waiter", loaderPackageInitComplete(rawReadU64(tokA)), 1u64)
    check("concurrent waiter woke with READY", fWait.get() == PKG_INIT_READY)

    // 2. Real 2-thread A<->B cycle detection:
    //    Main owns D; worker owns E, then waits on D; once worker is waiting on D,
    //    main calls Begin(E) and must immediately receive PKG_INIT_CYCLE!
    check("pkgInit D execute on main", loaderPackageInitBegin(pkgD, unitD, 0u32, tokA) == PKG_INIT_EXECUTE)
    let workerStarted = page + 64u64
    rawWriteU64(workerStarted, 0u64)
    let fCycle = spawn {
        =>
        let rE = loaderPackageInitBegin(pkgE, unitE, 0u32, tokB)
        rawWriteU64(workerStarted, 1u64)
        let rD = loaderPackageInitBegin(pkgD, unitD, 0u32, tokWait)
        let _ = loaderPackageInitComplete(rawReadU64(tokB))
        (rE, rD)
    }
    // Wait until worker owns E and enters Begin(D) waiter state
    while (rawReadU64(workerStarted) == 0u64) {
        sleep(Duration.millisecond * 1)
    }
    sleep(Duration.millisecond * 15)
    let cycleRes = loaderPackageInitBegin(pkgE, unitE, 0u32, tokWait)
    check("2-thread D<->E deadlock detected as PKG_INIT_CYCLE", cycleRes == PKG_INIT_CYCLE)
    // Now complete D so worker wakes with READY and finishes E.
    checkEqU64("complete D unblocks worker", loaderPackageInitComplete(rawReadU64(tokA)), 1u64)
    let (wE, wD) = fCycle.get()
    check("worker owned E (EXECUTE)", wE == PKG_INIT_EXECUTE)
    check("worker woke on D (READY)", wD == PKG_INIT_READY)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, 0u64)

    let _ = sysMunmap(page, 4096u64)
}

func testDynamicImageAndPackageLifecycle(): Unit {
    let r = sysMmap(0u64, 65536u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap dyn loader page", r.isOk())
    let page = r.valU64()
    g_testBumpBase = page + 32768u64
    g_testBumpPos = g_testBumpBase
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_OBJECT, fnAddrOf(testAllocObjectHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_ARRAY, fnAddrOf(testAllocArrayHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, fnAddrOf(testDlopenHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, fnAddrOf(testDlcloseHook))

    // Build synthetic image with 1 PackageInfo ("demo.app", version "1.2.3") + 1 global init func + 1 TypeInfo.
    let hdr = page + 0x100u64
    let initTbl = page + 0x400u64
    let pkg1 = page + 0x600u64
    let pkg2 = page + 0x800u64 // child package "demo.app.sub"
    let ti1 = page + 0xA00u64
    let gm1 = page + 0xB00u64
    let gf1 = page + 0xB80u64
    let strArea = page + 0xC00u64
    let libName1 = page + 0xD00u64
    let libName2 = page + 0xD80u64
    let symName = page + 0xE00u64

    writeCStr(strArea, "demo.app")
    writeCStr(strArea + 32u64, "1.2.3")
    writeCStr(strArea + 64u64, "demo.app.sub")
    writeCStr(strArea + 96u64, "1.2.4")
    writeCStr(strArea + 128u64, "demo.app:Widget")
    writeCStr(libName1, "/usr/lib/libdemo_app.so")
    writeCStr(libName2, "/usr/lib/libdemo_sub.so")
    writeCStr(symName, "demo_exported_fn")

    rawWriteU64(ti1 + TI_OFF_NAME, strArea + 128u64)
    rawWriteU8(ti1 + TI_OFF_TYPE, 128u8) // class

    // PackageInfo 1 ("demo.app"): 1 TI, 0 TT, 1 GM, 1 GF, related = pkg2
    rawWriteU64(pkg1 + 0u64, pkg2)
    rawWriteU32(pkg1 + 8u64, 1u32)
    rawWriteU32(pkg1 + 12u64, 0u32)
    rawWriteU32(pkg1 + 16u64, 1u32)
    rawWriteU32(pkg1 + 20u64, 1u32)
    rawWriteU8(pkg1 + 24u64, 1u8)
    rawWriteU64(pkg1 + 40u64, strArea - (pkg1 + 40u64))
    rawWriteU64(pkg1 + 48u64, (strArea + 32u64) - (pkg1 + 48u64))
    rawWriteU64(pkg1 + 72u64, ti1)
    rawWriteU64(pkg1 + 80u64, gm1 - (pkg1 + 80u64))
    rawWriteU64(pkg1 + 88u64, gf1 - (pkg1 + 88u64))

    // Header 1
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(initTbl, fnAddrOf(testGlobalInitFn))
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GLOBAL_INIT_FUNC) * 16u64, initTbl)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GLOBAL_INIT_FUNC) * 16u64 + 8u64, initTbl + 8u64)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * 16u64, pkg1)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * 16u64 + 8u64, pkg1 + 112u64)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_TYPE_INFO) * 16u64, ti1)
    rawWriteU64(hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_TYPE_INFO) * 16u64 + 8u64, ti1 + TYPE_INFO_BYTES)

    // PackageInfo 2 ("demo.app.sub") on Header 2
    let hdr2 = page + 0x1000u64
    rawWriteU8(pkg2 + 24u64, 1u8)
    rawWriteU64(pkg2 + 40u64, (strArea + 64u64) - (pkg2 + 40u64))
    rawWriteU64(pkg2 + 48u64, (strArea + 96u64) - (pkg2 + 48u64))
    rawWriteU32(hdr2 + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr2 + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(hdr2 + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * 16u64, pkg2)
    rawWriteU64(hdr2 + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * 16u64 + 8u64, pkg2 + 80u64)

    // Register subpackage via MRT_LibraryOnLoad
    checkEqU64("MRT_LibraryOnLoad hdr2", loaderLibraryOnLoad(hdr2, 1u32), 1u64)
    checkEqU64("GetPackageByQualifiedName finds sub", loaderGetPackageByQualifiedName(strArea + 64u64), pkg2)

    // Bind & LoadPackage for libdemo_app.so -> runs global init & creates snapshot!
    g_testInitCalls = 0u64
    g_testInitFailFlag = 0u64
    let _ = loaderBindLibraryImage(libName1, 0x5555_0001u64, hdr)
    let _ = loaderRegisterLibrarySymbol(0x5555_0001u64, symName, 0xCAFE_BABEu64)
    checkEqU64("FindCJSymbol hits registered sym", loaderFindCJSymbol(libName1, symName), 0xCAFE_BABEu64)

    let snap = loaderLoadPackage(libName1)
    check("CJ_MCC_LoadPackage returns snapshot ptr", snap > LOAD_PKG_FILENAME_REPEATED)
    checkEqU64("global init executed once", g_testInitCalls, 1u64)
    check("repeated filename returns LOAD_PKG_FILENAME_REPEATED", loaderLoadPackage(libName1) == LOAD_PKG_FILENAME_REPEATED)

    // Verify all CJ_MCC_GetPackage* on BOTH raw PackageInfo and snapshot!
    check("snap GetPackageName", readCStr(loaderGetPackageName(snap)) == "demo.app")
    check("snap GetPackageVersion", readCStr(loaderGetPackageVersion(snap)) == "1.2.3")
    check("snap GetPackageNumOfTypeInfos == 1", loaderGetPackageNumOfTypeInfos(snap) == 1u32)
    checkEqU64("snap GetPackageTypeInfo(0)", loaderGetPackageTypeInfo(snap, 0u32), ti1)
    check("snap GetPackageNumOfGlobalMethodInfos == 1", loaderGetPackageNumOfGlobalMethodInfos(snap) == 1u32)
    checkEqU64("snap GetPackageGlobalMethodInfo(0)", loaderGetPackageGlobalMethodInfo(snap, 0u32), gm1)
    check("snap GetPackageNumOfGlobalFieldInfos == 1", loaderGetPackageNumOfGlobalFieldInfos(snap) == 1u32)
    checkEqU64("snap GetPackageGlobalFieldInfo(0)", loaderGetPackageGlobalFieldInfo(snap, 0u32), gf1)
    check("snap GetRelatedPackageInfo non-null", loaderGetRelatedPackageInfo(snap) != 0u64)
    check("raw GetPackageName", readCStr(loaderGetPackageName(pkg1)) == "demo.app")

    // Verify CJ_MCC_GetSubPackages allocates Array<CPointer<Unit>> with length=1 ("demo.app.sub")!
    let arrayTi = page + 0x1400u64
    let rawArrayTi = page + 0x1500u64
    let arrFields = page + 0x1580u64
    rawWriteU32(arrayTi + TI_OFF_INSTANCE_SIZE, 24u32)
    rawWriteU64(arrayTi + TI_OFF_FIELDS, arrFields)
    rawWriteU64(arrFields, rawArrayTi)
    let subArrObj = loaderGetSubPackages(pkg1, arrayTi)
    check("GetSubPackages returned array obj", subArrObj != 0u64)
    checkEqU64("GetSubPackages length == 1", rawReadU64(subArrObj + 24u64), 1u64)
    let rawSubArr = rawReadU64(subArrObj + 8u64)
    checkEqU64("GetSubPackages[0] == pkg2", rawReadU64(rawSubArr + 16u64), pkg2)

    // Verify QualifiedName lookup (dot -> colon normalization!)
    let qname = page + 0x1600u64
    writeCStr(qname, "demo.app.Widget")
    checkEqU64("getTypeByQualifiedName normalizes dot->colon", loaderGetTypeByQualifiedName(qname), ti1)
    checkEqU64("GetTypeByMangledName exact", loaderGetTypeByMangledName(strArea + 128u64), ti1)

    // Retained image stays resident across MRT_LibraryUnLoad!
    let hdrRet = page + 0x1800u64
    rawWriteU32(hdrRet + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdrRet + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    g_testRetainerCalls = 0u64
    checkEqU64("MRT_LibraryOnLoadRetainedV1 ok", loaderLibraryOnLoadRetainedV1(hdrRet, 1u32, fnAddrOf(testRetainerCb)), 1u64)
    checkEqU64("retainer callback invoked", g_testRetainerCalls, 1u64)
    checkEqU64("MRT_LibraryUnLoad ignores retained", loaderLibraryUnLoad(hdrRet), 0u64)
    check("retained image still live", loaderImageSlot(hdrRet) != 0u64)

    // Non-retained UnloadCJLibrary + MRT_LibraryUnLoad removes image cleanly
    g_testDlcloseCount = 0u64
    checkEqI32("UnloadCJLibrary ok", loaderUnloadCJLibrary(libName1), LOADER_E_OK)
    checkEqU64("dlclose invoked", g_testDlcloseCount, 1u64)
    check("hdr1 unregistered", loaderImageSlot(hdr) == 0u64)
    checkEqU64("MRT_LibraryUnLoad hdr2 ok", loaderLibraryUnLoad(hdr2), 1u64)
    checkEqU64("FindCJSymbol after unload == 0", loaderFindCJSymbol(libName1, symName), 0u64)

    // Clean up hooks
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_OBJECT, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_ARRAY, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
    // The synthetic retained header shares this mapping with the other fixtures.
    check("unregister retained fixture before unmapping", loaderUnregisterImage(hdrRet))
    let _ = sysMunmap(page, 65536u64)
}

var recursiveTemplate = 0u64
var recursiveShell = 0u64
var recursiveUsesShell = 0u64
var recursiveEarlyId = 0u32
var recursiveEarlySubtype = false

@C
func recursiveSuper(_: UInt64, args: UInt64, _: UInt64): UInt64 {
    let base = rawReadU64(args)
    recursiveShell = loaderGetOrCreateTypeInfo(recursiveTemplate, 1u32, args)
    var child = recursiveShell
    let ptr = unsafe { UInt64(CPointer<UInt64>(inout child).toUIntNative()) }
    recursiveUsesShell = loaderGetOrCreateTypeInfo(recursiveTemplate + TYPE_TEMPLATE_BYTES, 1u32, ptr)
    recursiveEarlyId = rawReadU32(recursiveShell + TI_OFF_UUID)
    recursiveEarlySubtype = loaderIsSubType(recursiveShell, base)
    return base
}

func collisionWorker(keys: Array<UInt64>, itf: UInt64, seed: Int64, count: Int64): Bool {
    var outer = 0u64
    let out = unsafe { UInt64(CPointer<UInt64>(inout outer).toUIntNative()) }
    for (i in 0..count) {
        let k = (seed + i / 4) % keys.size
        let ti = keys[k]
        let index = UInt64(i % 4)
        let table = loaderGetMTableAndOuterTI(ti, itf, index, out)
        let expected = if (index % 2u64 == 0u64) { ti } else { ti + 256u64 }
        if (table != ti + 512u64 || outer != expected || loaderIsSubType(ti, itf + 256u64) != (k % 2 == 0)) { return false }
    }
    return true
}

func testCacheCollisions(): Unit {
    let size = 32u64 * 1024u64 * 1024u64
    let r = sysMmap(0u64, size, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("collision metadata mapping", r.isOk())
    if (!r.isOk()) { return }
    let itf = r.valU64()
    rawWriteU8(itf + TI_OFF_TYPE, 129u8)
    rawWriteU32(itf + TI_OFF_UUID, 9200u32)
    rawWriteU8(itf + 256u64 + TI_OFF_TYPE, 128u8)
    rawWriteU32(itf + 256u64 + TI_OFF_UUID, 9300u32)
    let keys = Array<UInt64>(12, repeat: 0u64)
    let set = dispatchSet(itf + 1024u64, itf)
    var ti = itf + 1024u64
    var n = 0
    while (n < keys.size && ti < itf + size) {
        if (dispatchSet(ti, itf) == set) {
            keys[n] = ti
            let ed = ti + 320u64
            let ft = ti + 512u64
            rawWriteU8(ti + TI_OFF_TYPE, 128u8)
            rawWriteU32(ti + TI_OFF_UUID, 9201u32 + UInt32(n))
            if (n % 2 == 0) { rawWriteU64(ti + TI_OFF_SUPER, itf + 256u64) }
            rawWriteU8(ti + TI_OFF_VALID_INHERIT_NUM, 1u8)
            rawWriteU64(ti + TI_OFF_VEXT, ti + 256u64)
            rawWriteU64(ti + 256u64, ed)
            rawWriteU8(ed + 4u64, 1u8)
            rawWriteU8(ed + 5u64, 7u8)
            rawWriteU8(ed + 6u64, 40u8)
            rawWriteU64(ed + 8u64, ti)
            rawWriteU64(ed + 16u64, itf)
            rawWriteU64(ed + 32u64, ft)
            for (i in 0..40) {
                rawWriteU64(ft + 320u64 + UInt64(i) * 8u64, ti + UInt64(i % 2) * 256u64)
            }
            checkEqU64("collision table", loaderGetMTable(ti, itf), ft)
            check("collision subtype", loaderIsSubType(ti, itf))
            check("new key admitted after eviction", cacheContains(ti, itf, true) && cacheContains(ti, itf, false))
            checkEqU64("wide index", loaderGetMethodOuterTI(ti, itf, 39u64), ti + 256u64)
            checkEqU64("out of bounds", loaderGetMethodOuterTI(ti, itf, 40u64), 0u64)
            n++
        }
        ti += 1024u64
    }
    check("found twelve colliding pairs", n == keys.size)
    if (n == keys.size) {
        var ts = KernelTimespec.fromNanos(0u64)
        let clock = unsafe { CPointer<KernelTimespec>(inout ts) }
        let start = sysClockMonotonicNanos(clock)
        let readers = Array<Future<Bool>>(8, { i => spawn { => collisionWorker(keys, itf, i, 100000) } })
        for (reader in readers) { check("consistent collision payload", reader.get()) }
        let elapsed = sysClockMonotonicNanos(clock) - start
        println("dispatch + subtype, 8 tasks, 12 colliding keys, 800000 pairs in ${elapsed} ns")
    }
    let _ = loaderPurgeImageMetadata(itf)
    let _ = sysMunmap(itf, size)
}

func lookupWorker(tt: UInt64, args: UInt64, ti: UInt64, itf: UInt64, other: UInt64,
    ft: UInt64, out: UInt64): UInt64 {
    let first = loaderGetOrCreateTypeInfo(tt, 4u32, args)
    if (first == 0u64 || rawReadU64(first + TI_OFF_SOURCE_GENERIC) != tt ||
        rawReadU32(first + TI_OFF_UUID) == 0u32) { return 0u64 }
    for (i in 0..5000) {
        let index = UInt64(i % 2)
        let table = loaderGetMTableAndOuterTI(ti, itf, index, out)
        let expected = if (index == 0u64) { ti } else { itf }
        if (table != ft || rawReadU64(out) != expected || !loaderIsSubType(ti, itf) ||
            loaderIsSubType(ti, other) || loaderGetOrCreateTypeInfo(tt, 4u32, args) != first) {
            return 0u64
        }
    }
    return first
}

func testOuterIndexOrder(): Unit {
    let region = sysMmap(0u64, 16384u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("map extension fixtures", region.isOk())
    if (region.isErr()) { return }
    let page = region.valU64()
    let ti = page + 128u64
    let alias = page + 256u64
    let itf = page + 384u64
    let collision = page + 512u64
    rawWriteU8(ti + TI_OFF_TYPE, 128u8)
    rawWriteU8(itf + TI_OFF_TYPE, 129u8)
    rawWriteU32(itf + TI_OFF_UUID, 9321u32)
    rawWriteU32(alias + TI_OFF_UUID, 9322u32)
    rawWriteU32(collision + TI_OFF_UUID, 9578u32)
    let first = page + 1024u64
    let last = first + 128u64 * 64u64
    // The first entry has no UUID yet. Fill two words with colliding
    // targets before publishing the concrete alias.
    for (i in 0..129) {
        let ed = first + UInt64(i) * 64u64
        rawWriteU8(ed + 4u64, 1u8)
        rawWriteU8(ed + 5u64, 6u8)
        rawWriteU8(ed + 6u64, 1u8)
        rawWriteU64(ed + 8u64, if (i == 0) { ti } else if (i == 128) { alias } else { collision })
        rawWriteU64(ed + 16u64, itf)
        if (i == 0) { rawWriteU64(ed + 24u64, fnAddrOf(testWhereFn)) }
        rawWriteU64(ed + 32u64, ed + 48u64)
        checkEqU64("register indexed extension", loaderTimRegisterOuterExtension(
            if (i == 0) { page } else { page + 8u64 }, ed), 1u64)
    }
    rawWriteU32(ti + TI_OFF_UUID, 9322u32)
    g_testWhereResult = 1u64
    checkEqU64("earlier fallback wins", loaderGetMTable(ti, itf), first + 48u64)
    g_testWhereResult = 0u64
    checkEqU64("later UUID alias wins", loaderGetMTable(ti, itf), last + 48u64)
    g_testWhereResult = 1u64
    checkEqU64("predicate rechecked after alias hit", loaderGetMTable(ti, itf), first + 48u64)
    let _ = loaderPurgeImageMetadata(page)
    checkEqU64("removed fallback skipped", loaderGetMTable(ti, itf), last + 48u64)
    let _ = loaderTimRegisterOuterExtension(page, first)
    checkEqU64("reused slot takes precedence", loaderGetMTable(ti, itf), first + 48u64)
    let _ = loaderPurgeImageMetadata(page)
    let _ = loaderPurgeImageMetadata(page + 8u64)
    checkEqU64("buckets empty after purge", loaderGetMTable(ti, itf), 0u64)
    let _ = sysMunmap(page, 16384u64)
}

// A loadable macro can add an interface to a receiver in a different,
// surviving image. The same header, template and ED addresses may be reused.
func testMacroLookupCache(): Unit {
    let r = sysMmap(0u64, 65536u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap macro metadata", r.isOk())
    let hdr = r.valU64()
    let tt = hdr + 0x400u64
    let ti = hdr + 0x500u64
    let itf = hdr + 0x600u64
    let other = hdr + 0x700u64
    let ed = hdr + 0x800u64
    let ft = hdr + 0x900u64
    let args = hdr + 0xA00u64
    let out = hdr + 0xB00u64
    let name = hdr + 0xC00u64
    writeCStr(name, "macro:Box")
    writeCStr(name + 32u64, "host:Receiver")
    rawWriteU64(ti, name + 32u64)
    rawWriteU8(ti + TI_OFF_TYPE, 128u8)
    rawWriteU32(ti + TI_OFF_UUID, 8100u32)
    rawWriteU8(itf + TI_OFF_TYPE, 129u8)
    rawWriteU32(itf + TI_OFF_UUID, 8101u32)
    rawWriteU8(other + TI_OFF_TYPE, 129u8)
    rawWriteU32(other + TI_OFF_UUID, 8102u32)
    rawWriteU64(tt, name)
    rawWriteU8(tt + 8u64, 128u8)
    rawWriteU8(tt + 12u64, 1u8)
    rawWriteU64(args, ti)
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let range = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_TYPE_TEMPLATE) * 16u64
    rawWriteU64(range, tt)
    rawWriteU64(range + 8u64, tt + TYPE_TEMPLATE_BYTES)
    checkEqU64("macro load", loaderLibraryOnLoad(hdr, 1u32), 1u64)
    check("no extension before registration", !loaderIsSubType(ti, itf))
    rawWriteU8(ed + 5u64, 7u8)
    rawWriteU8(ed + 6u64, 2u8)
    rawWriteU64(ed + 8u64, ti)
    rawWriteU64(ed + 16u64, fnAddrOf(testDynItfFn))
    rawWriteU64(ed + 32u64, ft)
    rawWriteU64(ft + 16u64, ti)
    rawWriteU64(ft + 24u64, itf)
    g_testDynItfResult = itf
    g_testDynItfCalls = 0u64
    checkEqU64("macro adds interface", loaderTimRegisterOuterExtension(hdr, ed), 1u64)
    check("registration invalidates negative", loaderIsSubType(ti, itf))
    check("positive hit on second API", loaderTypeInfoIsSubType(ti, itf) == 1u32)
    checkEqU64("positive hit skips callback", g_testDynItfCalls, 1u64)
    check("negative miss", !loaderIsSubType(ti, other))
    check("negative hit", !loaderIsSubType(ti, other))
    checkEqU64("negative hit skips callback", g_testDynItfCalls, 2u64)
    checkEqU64("macro method 0", loaderGetMTableAndOuterTI(ti, itf, 0u64, out), ft)
    checkEqU64("macro outer 0", rawReadU64(out), ti)
    checkEqU64("macro method 1", loaderGetMTableAndOuterTI(ti, itf, 1u64, out), ft)
    checkEqU64("macro outer 1", rawReadU64(out), itf)
    let first = loaderGetOrCreateTypeInfo(tt, 1u32, args)
    check("macro specialization", first != 0u64)
    checkEqU64("method hit after generic creation", loaderGetMTableAndOuterTI(ti, itf, 0u64, out), ft)
    checkEqU64("hit restores correct outer", rawReadU64(out), ti)
    checkEqU64("creation preserves dispatch cache", g_testDynItfCalls, 4u64)
    checkEqU64("shared table-only hit", loaderGetMTable(ti, itf), ft)
    checkEqU64("table-only hit", loaderGetMTable(ti, itf), ft)
    checkEqU64("outer-only hit", loaderGetMethodOuterTI(ti, itf, 1u64), itf)
    checkEqU64("split calls skip repeated callbacks", g_testDynItfCalls, 4u64)
    checkEqU64("unload macro", loaderLibraryUnLoad(hdr), 1u64)
    check("unload invalidates positive", !loaderIsSubType(ti, itf))
    checkEqU64("unload invalidates dispatch", loaderGetMTableAndOuterTI(ti, itf, 0u64, out), 0u64)
    checkEqU64("unload clears outer result", rawReadU64(out), 0u64)
    checkEqU64("reload at same address", loaderLibraryOnLoad(hdr, 1u32), 1u64)
    let second = loaderGetOrCreateTypeInfo(tt, 1u32, args)
    check("reloaded template has fresh specialization", second != 0u64 && second != first)
    // Readers get separate out words. Race their first four-argument
    // specialization and dispatch fills against unrelated image purges.
    rawWriteU8(ed + 4u64, 1u8)
    rawWriteU64(ed + 16u64, itf)
    rawWriteU64(args + 8u64, ti)
    rawWriteU64(args + 16u64, ti)
    rawWriteU64(args + 24u64, ti)
    let wide = tt + TYPE_TEMPLATE_BYTES
    rawWriteU64(wide, name)
    rawWriteU8(wide + 8u64, 128u8)
    rawWriteU8(wide + 12u64, 4u8)
    rawWriteU64(range + 8u64, wide + TYPE_TEMPLATE_BYTES)
    let _ = loaderIndexImageMetadata(hdr)
    let _ = loaderTimRegisterOuterExtension(hdr, ed)
    let readers = Array<Future<UInt64>>(4, { i =>
        spawn { => lookupWorker(wide, args, ti, itf, other, ft, out + UInt64(i) * 8u64) }
    })
    for (_ in 0..8) {
        let _ = loaderPurgeImageMetadata(hdr + 0x3000u64)
    }
    let expected = loaderGetOrCreateTypeInfo(wide, 4u32, args)
    check("concurrent specialization is complete", expected != 0u64)
    for (reader in readers) {
        checkEqU64("concurrent cache reader", reader.get(), expected)
    }
    rawWriteU64(args + 24u64, second)
    let distinct = loaderGetOrCreateTypeInfo(wide, 4u32, args)
    check("wide key compares last argument", distinct != 0u64 && distinct != expected)
    // A creator can intern a dependency keyed by its own unfinished
    // shell. Its subtype result must change when the super is installed.
    recursiveTemplate = wide + TYPE_TEMPLATE_BYTES
    let nested = recursiveTemplate + TYPE_TEMPLATE_BYTES
    rawWriteU64(recursiveTemplate, name)
    rawWriteU8(recursiveTemplate + 8u64, 128u8)
    rawWriteU8(recursiveTemplate + 12u64, 1u8)
    rawWriteU64(recursiveTemplate + 24u64, fnAddrOf(recursiveSuper))
    rawWriteU64(nested, name)
    rawWriteU8(nested + 8u64, 128u8)
    rawWriteU8(nested + 12u64, 1u8)
    rawWriteU64(range + 8u64, nested + TYPE_TEMPLATE_BYTES)
    let _ = loaderIndexImageMetadata(hdr)
    let complete = loaderGetOrCreateTypeInfo(recursiveTemplate, 1u32, args)
    check("recursive shell reused", complete != 0u64 && recursiveShell == complete)
    check("shell identity stays private until super ready", recursiveEarlyId == 0u32 &&
        rawReadU32(complete + TI_OFF_UUID) != 0u32)
    check("unfinished subtype was not cached", !recursiveEarlySubtype && loaderIsSubType(complete, ti))
    rawWriteU64(args, complete)
    check("nested dependency uses completed shell", recursiveUsesShell != 0u64 &&
        loaderGetOrCreateTypeInfo(nested, 1u32, args) == recursiveUsesShell)
    checkEqU64("unload replacement", loaderLibraryUnLoad(hdr), 1u64)
    let _ = sysMunmap(hdr, 65536u64)
}

func testTypeInfoManagerAndVmt(): Unit {
    let r = sysMmap(0u64, 65536u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap tim page", r.isOk())
    let page = r.valU64()

    // Set up primitive Int64 TypeInfo + Ref class Base + Subclass + Interface I1 + I2
    let int64Ti = page + 0x100u64
    let baseTi = page + 0x200u64
    let subTi = page + 0x300u64
    let itf1Ti = page + 0x400u64
    let itf2Ti = page + 0x500u64
    let boxTt = page + 0x600u64
    let tupTt = page + 0x700u64
    let strs = page + 0x800u64

    writeCStr(strs, "Int64")
    writeCStr(strs + 32u64, "demo:Base")
    writeCStr(strs + 64u64, "demo:Sub")
    writeCStr(strs + 96u64, "demo:I1")
    writeCStr(strs + 128u64, "demo:I2")
    writeCStr(strs + 160u64, "demo:Box")
    writeCStr(strs + 192u64, "Tuple")

    // Int64 (kind=11, size=8, align=8, uuid=1001)
    rawWriteU64(int64Ti + TI_OFF_NAME, strs)
    rawWriteU8(int64Ti + TI_OFF_TYPE, 11u8)
    rawWriteU32(int64Ti + TI_OFF_INSTANCE_SIZE, 8u32)
    rawWriteU8(int64Ti + TI_OFF_ALIGN, 8u8)
    rawWriteU32(int64Ti + TI_OFF_UUID, 1001u32)

    // Base (class=-128 -> 128u8, uuid=1002)
    rawWriteU64(baseTi + TI_OFF_NAME, strs + 32u64)
    rawWriteU8(baseTi + TI_OFF_TYPE, 128u8)
    rawWriteU8(baseTi + TI_OFF_ALIGN, 8u8)
    rawWriteU32(baseTi + TI_OFF_UUID, 1002u32)

    // Sub <: Base (uuid=1003)
    rawWriteU64(subTi + TI_OFF_NAME, strs + 64u64)
    rawWriteU8(subTi + TI_OFF_TYPE, 128u8)
    rawWriteU8(subTi + TI_OFF_ALIGN, 8u8)
    rawWriteU32(subTi + TI_OFF_UUID, 1003u32)
    rawWriteU64(subTi + TI_OFF_SUPER, baseTi)

    // I1, I2 (interface=-127 -> 129u8, uuid=1004, 1005)
    rawWriteU64(itf1Ti + TI_OFF_NAME, strs + 96u64)
    rawWriteU8(itf1Ti + TI_OFF_TYPE, 129u8)
    rawWriteU32(itf1Ti + TI_OFF_UUID, 1004u32)
    rawWriteU64(itf2Ti + TI_OFF_NAME, strs + 128u64)
    rawWriteU8(itf2Ti + TI_OFF_TYPE, 129u8)
    rawWriteU32(itf2Ti + TI_OFF_UUID, 1005u32)

    // 1. Generic TypeTemplate `demo:Box<T>` (class, 2 fields: T and Int64, super=Base)
    let fieldFns = page + 0xA00u64
    rawWriteU64(fieldFns, fnAddrOf(testFieldFn))
    rawWriteU64(fieldFns + 8u64, fnAddrOf(testFieldFn))
    g_testFieldTiToReturn = 0u64 // returns args[0]
    g_testSuperTiToReturn = baseTi
    rawWriteU64(boxTt + TT_OFF_NAME, strs + 160u64)
    rawWriteU8(boxTt + 8u64, 128u8)          // class
    rawWriteU8(boxTt + TT_OFF_FLAG, 0u8)
    rawWriteU8(boxTt + 10u64, 2u8)           // fieldNum = 2
    rawWriteU8(boxTt + 12u64, 1u8)           // typeArgsNum = 1
    rawWriteU64(boxTt + 16u64, fieldFns)
    rawWriteU64(boxTt + 24u64, fnAddrOf(testSuperFn))

    let argsBuf = page + 0xA80u64
    rawWriteU64(argsBuf, baseTi)
    let boxBase1 = loaderGetOrCreateTypeInfo(boxTt, 1u32, argsBuf)
    let boxBase2 = loaderGetOrCreateTypeInfo(boxTt, 1u32, argsBuf)
    check("GetOrCreateTypeInfo returns non-null", boxBase1 != 0u64)
    checkEqU64("GetOrCreateTypeInfo interned (fast map hit)", boxBase1, boxBase2)
    check("GetOrCreateTypeInfo canonical name", readCStr(rawReadU64(boxBase1 + TI_OFF_NAME)) == "demo:Box<demo:Base>")
    check("GetOrCreateTypeInfo instanceSize == 16", rawReadU32(boxBase1 + TI_OFF_INSTANCE_SIZE) == 16u32)
    checkEqU64("GetOrCreateTypeInfo super == Base", rawReadU64(boxBase1 + TI_OFF_SUPER), baseTi)
    // Both fields are refs -> GCTib inline tag has bits 0, 1, and sign bit 63 set!
    checkEqU64("GetOrCreateTypeInfo GCTib bits 0&1", rawReadU64(boxBase1 + TI_OFF_GCTIB), (1u64 << 63u64) | 3u64)

    // 2. GetOrCreateTypeInfoForReflect with CJArray<TypeInfo*>
    let boxRi = page + 0x1800u64
    let boxDecl = page + 0x1840u64
    let boxParams = page + 0x1880u64
    rawWriteU64(boxTt + TT_OFF_REFLECT_INFO, boxRi)
    rawWriteU64(boxRi + 32u64, boxDecl)
    rawWriteU8(boxDecl + 9u64, 1u8)
    rawWriteU64(boxDecl + 16u64, boxParams)
    rawWriteU64(boxParams, boxParams + 16u64)
    rawWriteU8(boxParams + 24u64, 255u8)
    let rawArr = page + 0xB00u64
    let cjArr = page + 0xB80u64
    rawWriteU64(rawArr + 8u64, 1u64)
    rawWriteU64(rawArr + 16u64, baseTi)
    rawWriteU64(cjArr, rawArr)
    rawWriteU64(cjArr + 8u64, 0u64)
    rawWriteU64(cjArr + 16u64, 1u64)
    checkEqU64("GetOrCreateTypeInfoForReflect matches interned", loaderGetOrCreateTypeInfoForReflect(boxTt, cjArr), boxBase1)

    // 3. Tuple TypeInfo creation + CJ_MCC_IsTupleTypeOf
    rawWriteU64(tupTt + TT_OFF_NAME, strs + 192u64)
    rawWriteU8(tupTt + 8u64, 21u8) // TYPE_KIND_TUPLE
    let tupSubArgs = page + 0xC00u64
    let tupBaseArgs = page + 0xC20u64
    rawWriteU64(tupSubArgs, subTi)
    rawWriteU64(tupSubArgs + 8u64, int64Ti)
    rawWriteU64(tupBaseArgs, baseTi)
    rawWriteU64(tupBaseArgs + 8u64, int64Ti)
    let tupSubTi = loaderGetOrCreateTypeInfo(tupTt, 2u32, tupSubArgs)
    let tupBaseTi = loaderGetOrCreateTypeInfo(tupTt, 2u32, tupBaseArgs)
    let subObj = page + 0xC80u64
    rawWriteU64(subObj, subTi)
    let boxedTup = page + 0xCA0u64
    rawWriteU64(boxedTup, tupSubTi)
    rawWriteU64(boxedTup + 8u64, subObj)
    rawWriteU64(boxedTup + 16u64, 99u64)
    check("IsTupleTypeOf (Sub,Int64) is (Base,Int64)", loaderIsTupleTypeOf(boxedTup, 0u64, tupBaseTi))
    let baseObj = page + 0xCD0u64
    rawWriteU64(baseObj, baseTi)
    rawWriteU64(boxedTup, tupBaseTi)
    rawWriteU64(boxedTup + 8u64, baseObj)
    check("IsTupleTypeOf (Base,Int64) is NOT (Sub,Int64)", !loaderIsTupleTypeOf(boxedTup, 0u64, tupSubTi))

    // 4. VMT Update (`CJ_MCC_UpdateVMT`) + GetMTable + GetMethodOuterTI + GetMTableAndOuterTI
    let itfVext = page + 0xE00u64
    let itfEd = page + 0xE20u64
    let itfFt = page + 0xE80u64
    rawWriteU64(itfFt, 0x1001u64)
    rawWriteU64(itfFt + 8u64, 0x1002u64)
    rawWriteU64(itfFt + 16u64, 0x1003u64)
    rawWriteU8(itfEd + 4u64, 1u8)          // isInterfaceTypeInfo = 1
    rawWriteU8(itfEd + 5u64, 6u8)          // updated
    rawWriteU8(itfEd + 6u64, 3u8)          // funcTableSize = 3
    rawWriteU64(itfEd + 16u64, itf1Ti)
    rawWriteU64(itfEd + 32u64, itfFt)
    rawWriteU64(itfVext, itfEd)
    rawWriteU64(itf1Ti + TI_OFF_VEXT, itfVext)

    // Sub has an outdated ExtensionData for I1 (size 1 instead of 3, hasOuterTiFastPath=1, not yet updated)
    let subVext = page + 0xF00u64
    let subEd = page + 0xF20u64
    let subOldFt = page + 0xF80u64
    rawWriteU64(subOldFt, 0x2001u64)       // override slot 0
    rawWriteU64(subOldFt + 8u64, subTi)    // outerTi for slot 0
    rawWriteU8(subEd + 4u64, 1u8)          // isInterfaceTypeInfo = 1
    rawWriteU8(subEd + 5u64, 1u8)          // bit-0 outerTiFastPath, bits 1&2 = 0 (not updated)
    rawWriteU8(subEd + 6u64, 1u8)          // funcTableSize = 1
    rawWriteU64(subEd + 8u64, subTi)
    rawWriteU64(subEd + 16u64, itf1Ti)
    rawWriteU64(subEd + 32u64, subOldFt)
    rawWriteU64(subVext, subEd)
    rawWriteU64(subTi + TI_OFF_VEXT, subVext)
    rawWriteU8(subTi + TI_OFF_VALID_INHERIT_NUM, 1u8)

    // Register outer extension for Sub -> I2 (with dynamic whereCondFn)
    let outerEd = page + 0x1000u64
    let outerFt = page + 0x1060u64
    rawWriteU64(outerFt, 0x3001u64)
    rawWriteU8(outerEd + 4u64, 0u8)        // dynamic interfaceFn
    rawWriteU8(outerEd + 5u64, 6u8)        // updated
    rawWriteU8(outerEd + 6u64, 1u8)
    rawWriteU64(outerEd + 8u64, subTi)
    rawWriteU64(outerEd + 16u64, fnAddrOf(testDynItfFn))
    rawWriteU64(outerEd + 24u64, fnAddrOf(testWhereFn))
    rawWriteU64(outerEd + 32u64, outerFt)
    g_testDynItfResult = itf2Ti
    g_testWhereResult = 1u64
    let _ = loaderTimRegisterOuterExtension(page, outerEd)

    // Trigger UpdateVMT via GetMTableAndOuterTI
    let outerOut = page + 0x1100u64
    let newFt = loaderGetMTableAndOuterTI(subTi, itf1Ti, 0u64, outerOut)
    check("UpdateVMT grew funcTable", newFt != 0u64 && newFt != subOldFt)
    checkEqU64("VMT slot 0 preserved", rawReadU64(newFt), 0x2001u64)
    checkEqU64("VMT slot 1 filled from I1", rawReadU64(newFt + 8u64), 0x1002u64)
    checkEqU64("VMT slot 2 filled from I1", rawReadU64(newFt + 16u64), 0x1003u64)
    checkEqU64("GetMethodOuterTI slot 0 == Sub", rawReadU64(outerOut), subTi)
    check("Sub <: I2 via outer dynamic extension", loaderIsSubType(subTi, itf2Ti))
    checkEqU64("GetMTable(Sub, I2) == outerFt", loaderGetMTable(subTi, itf2Ti), outerFt)
    g_whereReaders = 0u64
    check("GetNumOfInterface(Sub) == 2", loaderGetNumOfInterface(subTi) == 2u32)
    check("interface enumeration holds image reader", g_whereReaders > 0u64)
    checkEqU64("GetInterface(Sub, 0) == I1", loaderGetInterface(subTi, 0u32), itf1Ti)
    checkEqU64("GetInterface(Sub, 1) == I2", loaderGetInterface(subTi, 1u32), itf2Ti)

    // When whereCondFn returns 0, outer extension no longer matches!
    g_testWhereResult = 0u64
    check("whereCond=0 excludes I2", !loaderIsSubType(subTi, itf2Ti))
    check("GetNumOfInterface(Sub) == 1 when where=0", loaderGetNumOfInterface(subTi) == 1u32)

    // Generic receiver outerTiFunc dispatch (`ExtensionData.h:98`)
    let genOuterEd = page + 0x1200u64
    let genOuterFt = page + 0x1260u64
    rawWriteU64(genOuterFt, 0x4001u64)
    rawWriteU64(genOuterFt + 8u64, fnAddrOf(testOuterTiFn))
    rawWriteU8(genOuterEd + 4u64, 1u8)
    rawWriteU8(genOuterEd + 5u64, 7u8) // updated + outerTiFastPath
    rawWriteU8(genOuterEd + 6u64, 1u8)
    rawWriteU32(genOuterEd + 0u64, 1u32) // generic target
    rawWriteU64(genOuterEd + 8u64, boxTt)
    rawWriteU64(genOuterEd + 16u64, itf1Ti)
    rawWriteU64(genOuterEd + 32u64, genOuterFt)
    let _ = loaderTimRegisterOuterExtension(page, genOuterEd)
    g_testOuterTiResult = boxBase1
    checkEqU64("GetMethodOuterTI generic outerTiFunc", loaderGetMethodOuterTI(boxBase1, itf1Ti, 0u64), boxBase1)

    // Regression: generic subclass inheriting concrete superclass (`argNum == 0`)
    // with SentinelI8Ptr (0x1) in outerTypes[0] must NOT call 0x1 as an outerTiFunc,
    // and a conditional subclass override must NOT be shadowed by the superclass ExtensionData.
    let concreteBaseEd = page + 0x1300u64
    let concreteBaseFt = page + 0x1360u64
    let concreteBaseVext = page + 0x13A0u64
    rawWriteU64(concreteBaseFt, 0x5001u64)
    rawWriteU64(concreteBaseFt + 8u64, 1u64) // SentinelI8Ptr (0x1)
    rawWriteU8(concreteBaseEd + 4u64, 1u8)   // fixed interface/class TypeInfo
    rawWriteU8(concreteBaseEd + 5u64, 7u8)   // updated + outerTiFastPath
    rawWriteU8(concreteBaseEd + 6u64, 1u8)   // funcTableSize = 1
    rawWriteU32(concreteBaseEd + 0u64, 0u32) // concrete target (argNum == 0)
    rawWriteU64(concreteBaseEd + 8u64, baseTi)
    rawWriteU64(concreteBaseEd + 16u64, baseTi)
    rawWriteU64(concreteBaseEd + 32u64, concreteBaseFt)
    rawWriteU64(concreteBaseVext, concreteBaseEd)
    rawWriteU64(baseTi + TI_OFF_VEXT, concreteBaseVext)
    rawWriteU8(baseTi + TI_OFF_VALID_INHERIT_NUM, 1u8)
    // boxBase1 (`demo:Box<demo:Base>`) inherits concrete `baseTi` and has no override yet:
    // outerTI must return SentinelI8Ptr (0x1) directly without jumping to 0x1.
    let sentinelOut = page + 0x13E0u64
    let baseTbl = loaderGetMTableAndOuterTI(boxBase1, baseTi, 0u64, sentinelOut)
    checkEqU64("concrete super ExtensionData mtable for generic subclass", baseTbl, concreteBaseFt)
    checkEqU64("concrete super ExtensionData sentinel outerTI not invoked", rawReadU64(sentinelOut), 1u64)

    // Now test a distinct generic subclass `Box<Sub>` with a conditional ExtensionData
    // overriding `baseTi`: `findExtensionDataInHierarchy` / `timFindExtensionDataAny`
    // must pick it instead of `baseTi`'s concrete superclass ExtensionData.
    rawWriteU64(argsBuf, subTi)
    let boxSub1 = loaderGetOrCreateTypeInfo(boxTt, 1u32, argsBuf)
    let condSubEd = page + 0x1400u64
    let condSubFt = page + 0x1460u64
    let condSubVext = page + 0x14A0u64
    rawWriteU64(condSubFt, 0x6001u64)
    rawWriteU64(condSubFt + 8u64, fnAddrOf(testOuterTiFn))
    rawWriteU8(condSubEd + 4u64, 1u8)
    rawWriteU8(condSubEd + 5u64, 7u8)
    rawWriteU8(condSubEd + 6u64, 1u8)
    rawWriteU32(condSubEd + 0u64, 1u32) // generic target
    rawWriteU64(condSubEd + 8u64, boxTt)
    rawWriteU64(condSubEd + 16u64, baseTi)
    rawWriteU64(condSubEd + 24u64, fnAddrOf(testWhereFn))
    rawWriteU64(condSubEd + 32u64, condSubFt)
    rawWriteU64(condSubVext, condSubEd)
    rawWriteU64(boxSub1 + TI_OFF_VEXT, condSubVext)
    rawWriteU8(boxSub1 + TI_OFF_VALID_INHERIT_NUM, 1u8)
    g_testWhereResult = 1u64
    g_testOuterTiResult = boxSub1
    let subOut = page + 0x14E0u64
    let subTbl = loaderGetMTableAndOuterTI(boxSub1, baseTi, 0u64, subOut)
    checkEqU64("conditional subclass override not shadowed by concrete super", subTbl, condSubFt)
    checkEqU64("conditional subclass override outerTI", rawReadU64(subOut), boxSub1)

    let _ = loaderPurgeImageMetadata(page)
    let _ = sysMunmap(page, 65536u64)
}

func testReflectRuntimeAndRawData(): Unit {
    let r = sysMmap(0u64, 65536u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap reflect runtime page", r.isOk())
    let page = r.valU64()
    g_testBumpBase = page + 32768u64
    g_testBumpPos = g_testBumpBase
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_OBJECT, fnAddrOf(testAllocObjectHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_ARRAY, fnAddrOf(testAllocArrayHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_PIN_ARRAY, fnAddrOf(testPinArrayHook))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_IS_HEAP_ADDR, fnAddrOf(testIsHeapAddrHook))

    // 1. AcquireRawData / ReleaseRawData on heap vs non-heap array
    let heapArr = g_testBumpPos
    g_testBumpPos = g_testBumpPos + 64u64
    rawWriteU64(heapArr + 8u64, 4u64)
    rawWriteU64(heapArr + 16u64, 0xDEADBEEF_12345678u64)
    let isCopyAddr = page + 0x100u64
    rawWriteU8(isCopyAddr, 1u8)
    g_testPinEnterCount = 0u64
    g_testPinExitCount = 0u64
    let rawPtr = loaderAcquireRawData(heapArr, isCopyAddr)
    checkEqU64("AcquireRawData returns array+16", rawPtr, heapArr + 16u64)
    check("AcquireRawData sets *isCopy=0", rawReadU8(isCopyAddr) == 0u8)
    checkEqU64("AcquireRawData pins heap array", g_testPinEnterCount, 1u64)
    checkEqU64("AcquireRawData content readable", rawReadU64(rawPtr), 0xDEADBEEF_12345678u64)
    let _ = loaderReleaseRawData(heapArr, rawPtr)
    checkEqU64("ReleaseRawData unpins heap array", g_testPinExitCount, 1u64)
    // Non-heap (stack) array skips pinning
    let stackArr = page + 0x140u64
    let stackRaw = loaderAcquireRawData(stackArr, isCopyAddr)
    checkEqU64("AcquireRawData stack array+16", stackRaw, stackArr + 16u64)
    checkEqU64("stack array does not pin", g_testPinEnterCount, 1u64)

    // 2. Annotations on TypeInfo, MethodInfo, InstanceFieldInfo, StaticFieldInfo, ParameterInfo
    let arrayTi = page + 0x200u64
    rawWriteU32(arrayTi + TI_OFF_INSTANCE_SIZE, 24u32)
    let clsTi = page + 0x300u64
    let clsRi = page + 0x380u64
    rawWriteU8(clsTi + TI_OFF_TYPE, 128u8)
    rawWriteU8(clsTi + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(clsTi + TI_OFF_REFLECT, clsRi)
    rawWriteU64(clsRi + 24u64, fnAddrOf(testAnnotFn))
    let tiAnn = loaderGetTypeInfoAnnotations(clsTi, arrayTi)
    check("GetTypeInfoAnnotations returned boxed array", tiAnn != 0u64)
    checkEqU64("GetTypeInfoAnnotations copied sret word0", rawReadU64(tiAnn + 8u64), 0x1122334455667788u64)
    checkEqU64("GetTypeInfoAnnotations copied sret len", rawReadU64(tiAnn + 24u64), 3u64)

    let mi = page + 0x400u64
    let ifi = page + 0x480u64
    let sfi = page + 0x4C0u64
    let pi = page + 0x520u64
    rawWriteU64(mi + 32u64, fnAddrOf(testAnnotFn))
    rawWriteU64(ifi + 8u64, fnAddrOf(testAnnotFn))
    rawWriteU64(sfi + 32u64, fnAddrOf(testAnnotFn))
    rawWriteU64(pi + 24u64, fnAddrOf(testAnnotFn))
    checkEqU64("GetMethodAnnotations", rawReadU64(loaderGetMethodAnnotations(mi, arrayTi) + 8u64), 0x1122334455667788u64)
    checkEqU64("GetInstanceFieldAnnotations", rawReadU64(loaderGetInstanceFieldAnnotations(ifi, arrayTi) + 8u64), 0x1122334455667788u64)
    checkEqU64("GetStaticFieldAnnotations", rawReadU64(loaderGetStaticFieldAnnotations(sfi, arrayTi) + 8u64), 0x1122334455667788u64)
    checkEqU64("GetParameterAnnotations", rawReadU64(loaderGetParameterAnnotations(pi, arrayTi) + 8u64), 0x1122334455667788u64)

    // 3. Instance & Static Field Get/Set (PRIMITIVE Int64 + REF)
    let intTi = page + 0x600u64
    let refTi = page + 0x680u64
    rawWriteU8(intTi + TI_OFF_TYPE, 11u8)
    rawWriteU32(intTi + TI_OFF_INSTANCE_SIZE, 8u32)
    rawWriteU8(intTi + TI_OFF_ALIGN, 8u8)
    rawWriteU32(intTi + TI_OFF_UUID, 2001u32)
    rawWriteU8(refTi + TI_OFF_TYPE, 128u8)
    rawWriteU32(refTi + TI_OFF_UUID, 2002u32)

    let offsets = page + 0x700u64
    let fields = page + 0x720u64
    rawWriteU32(offsets, 0u32)
    rawWriteU32(offsets + 4u64, 8u32)
    rawWriteU64(fields, intTi)
    rawWriteU64(fields + 8u64, refTi)
    rawWriteU8(clsTi + TI_OFF_FIELD_NUM, 2u8)
    rawWriteU64(clsTi + TI_OFF_FIELD_OFFSETS, offsets)
    rawWriteU64(clsTi + TI_OFF_FIELDS, fields)

    let obj = page + 0x780u64
    rawWriteU64(obj, clsTi)
    rawWriteU64(obj + 8u64, 123456u64)
    rawWriteU64(obj + 16u64, 0xABCDE0u64)

    rawWriteU32(ifi + 4u64, 0u32) // fieldIdx 0 = Int64
    let managed = unsafe { testAllocObjectHook(clsTi, 24u64, 0u64) }
    rawWriteU64(managed + 8u64, 456u64)
    g_moveSource = managed
    let copy = loaderGetInstanceFieldValue(ifi, clsTi, managed)
    g_moveSource = 0u64
    checkEqU64("boxing protects receiver across allocation", rawReadU64(copy + 8u64), 456u64)
    checkEqU64("boxing balances receiver pin", g_testPinEnterCount, g_testPinExitCount)
    let boxedInt = loaderGetInstanceFieldValue(ifi, clsTi, obj)
    checkEqU64("GetInstanceFieldValue(Int64) boxed value", rawReadU64(boxedInt + 8u64), 123456u64)
    rawWriteU64(boxedInt + 8u64, 987654u64)
    let _ = loaderSetInstanceFieldValue(ifi, clsTi, obj, boxedInt)
    checkEqU64("SetInstanceFieldValue(Int64) updated", rawReadU64(obj + 8u64), 987654u64)

    rawWriteU32(ifi + 4u64, 1u32) // fieldIdx 1 = Ref
    checkEqU64("GetInstanceFieldValue(Ref)", loaderGetInstanceFieldValue(ifi, clsTi, obj), 0xABCDE0u64)
    let _ = loaderSetInstanceFieldValue(ifi, clsTi, obj, 0x123450u64)
    checkEqU64("SetInstanceFieldValue(Ref)", rawReadU64(obj + 16u64), 0x123450u64)

    let staticSlot = page + 0x7C0u64
    rawWriteU64(staticSlot, 777u64)
    rawWriteU64(sfi + 16u64, intTi)
    rawWriteU64(sfi + 24u64, staticSlot)
    let boxedStatic = loaderGetStaticFieldValue(sfi)
    checkEqU64("GetStaticFieldValue(Int64)", rawReadU64(boxedStatic + 8u64), 777u64)
    rawWriteU64(boxedStatic + 8u64, 888u64)
    let _ = loaderSetStaticFieldValue(sfi, boxedStatic)
    checkEqU64("SetStaticFieldValue(Int64)", rawReadU64(staticSlot), 888u64)

    // 4. MethodReturnType, ActualParameterInfo & CheckMethodActualArgs
    rawWriteU8(mi + 12u64, 1u8) // actualParametersCnt = 1
    rawWriteU64(mi + 24u64, intTi) // returnType
    rawWriteU64(mi + 48u64, pi - (mi + 48u64))
    rawWriteU64(pi + 16u64, intTi)
    checkEqU64("GetMethodReturnType", loaderGetMethodReturnType(mi), intTi)
    checkEqU64("GetActualParameterInfo(0)", loaderGetActualParameterInfo(mi, 0u32), pi)
    let argRaw = page + 0x800u64
    let argArr = page + 0x840u64
    rawWriteU64(argRaw + 8u64, 1u64)
    rawWriteU64(argRaw + 16u64, boxedInt) // boxedInt has header == intTi
    rawWriteU64(argArr, argRaw)
    rawWriteU64(argArr + 8u64, 0u64)
    rawWriteU64(argArr + 16u64, 1u64)
    check("CheckMethodActualArgs valid", loaderCheckMethodActualArgs(mi, 0u64, argArr))
    rawWriteU64(argRaw + 16u64, obj) // obj has header == clsTi != intTi
    check("CheckMethodActualArgs rejects wrong type", !loaderCheckMethodActualArgs(mi, 0u64, argArr))

    // 5. Enum field types, GetEnumConstructorInfoFromAny, GetAssociatedValues
    let enumTi = page + 0x900u64
    let enumEi = page + 0x980u64
    let ctors = page + 0xA00u64
    let ctor0Ti = page + 0xA80u64
    let ctor1Ti = page + 0xB00u64
    let ctor1Fields = page + 0xB80u64
    let ctor1Offsets = page + 0xBA0u64
    let rawAssocTi = page + 0xBC0u64
    let assocArrTi = page + 0xC20u64
    let assocArrFields = page + 0xC80u64
    writeCStr(page + 0xCC0u64, "A")
    writeCStr(page + 0xCC8u64, "B")

    rawWriteU8(enumTi + TI_OFF_TYPE, 23u8) // ENUM
    rawWriteU8(enumTi + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(enumTi + TI_OFF_REFLECT, enumEi)
    rawWriteU64(enumEi + EI_OFF_CTORS, ctors - (enumEi + EI_OFF_CTORS))
    rawWriteU32(enumEi + EI_OFF_CTOR_CNT, 2u32)
    // ctor 0 ("A"), ctor 1 ("B" with tag + Int64 payload)
    rawWriteU64(ctors, (page + 0xCC0u64) - ctors)
    rawWriteU64(ctors + 8u64, ctor0Ti)
    rawWriteU64(ctors + 16u64, (page + 0xCC8u64) - (ctors + 16u64))
    rawWriteU64(ctors + 24u64, ctor1Ti)

    rawWriteU8(ctor1Ti + TI_OFF_TYPE, 23u8)
    rawWriteU8(ctor1Ti + TI_OFF_FIELD_NUM, 2u8) // tag + 1 associated Int64
    rawWriteU32(ctor1Ti + TI_OFF_INSTANCE_SIZE, 16u32)
    rawWriteU64(ctor1Ti + TI_OFF_SUPER, enumTi)
    rawWriteU64(ctor1Ti + TI_OFF_FIELDS, ctor1Fields)
    rawWriteU64(ctor1Ti + TI_OFF_FIELD_OFFSETS, ctor1Offsets)
    rawWriteU64(ctor1Fields, intTi)
    rawWriteU64(ctor1Fields + 8u64, intTi)
    rawWriteU32(ctor1Offsets, 0u32)
    rawWriteU32(ctor1Offsets + 4u64, 8u32)

    check("GetNumOfFieldTypes skips enum tag", loaderGetNumOfFieldTypes(ctor1Ti) == 1u32)
    checkEqU64("GetFieldTypes skips enum tag", loaderGetFieldTypes(ctor1Ti), ctor1Fields + 8u64)

    let enumObj = page + 0xD00u64
    rawWriteU64(enumObj, enumTi)
    rawWriteU32(enumObj + 8u64, 1u32)       // tag = 1 ("B")
    rawWriteU64(enumObj + 16u64, 424242u64) // associated Int64 payload
    let ctorFound = loaderGetEnumConstructorInfoFromAny(enumObj)
    checkEqU64("GetEnumConstructorInfoFromAny == ctor1", ctorFound, ctors + 16u64)
    check("ctor1 name == B", readCStr(UInt64(loaderGetEnumConstructorName(CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(ctorFound) })).toUIntNative())) == "B")

    rawWriteU32(assocArrTi + TI_OFF_INSTANCE_SIZE, 24u32)
    rawWriteU64(assocArrTi + TI_OFF_FIELDS, assocArrFields)
    rawWriteU64(assocArrFields, rawAssocTi)
    let assocObj = loaderGetAssociatedValues(enumObj, assocArrTi)
    check("GetAssociatedValues non-null", assocObj != 0u64)
    checkEqU64("GetAssociatedValues len == 1", rawReadU64(assocObj + 24u64), 1u64)
    let assocRaw = rawReadU64(assocObj + 8u64)
    let elem0Box = rawReadU64(assocRaw + 16u64)
    checkEqU64("GetAssociatedValues[0] == 424242", rawReadU64(elem0Box + 8u64), 424242u64)

    // Clean up hooks
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_OBJECT, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ALLOC_ARRAY, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_PIN_ARRAY, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_IS_HEAP_ADDR, 0u64)
    let _ = sysMunmap(page, 65536u64)
}

func testGenericMetadataBounds(): Unit {
    let r = sysMmap(0u64, 16384u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    let p = r.valU64()
    let formal = p + 128u64
    let bound = p + 256u64
    let open = p + 384u64
    let tt = p + 512u64
    let ed = p + 640u64
    let table = p + 704u64
    let constraints = p + 768u64
    rawWriteU8(formal + TI_OFF_TYPE, 255u8)
    rawWriteU32(formal + 12u64, 1u32)
    rawWriteU64(formal + 16u64, constraints)
    rawWriteU64(constraints, bound)
    rawWriteU8(bound + TI_OFF_TYPE, 129u8)
    rawWriteU8(open + TI_OFF_TYPE, 254u8)
    rawWriteU64(open + 24u64, tt)
    rawWriteU64(tt + TT_OFF_VEXT, table)
    rawWriteU64(table, ed)
    rawWriteU32(ed, 1u32)
    rawWriteU8(ed + 4u64, 1u8)
    rawWriteU64(ed + 8u64, tt)
    rawWriteU64(ed + 16u64, bound)
    check("formal parameter uses declared constraints", loaderIsSubType(formal, bound))
    check("open application uses fixed interfaces", loaderIsSubType(open, bound))
    rawWriteU64(ed + 24u64, 1u64)
    check("open application skips conditional interface", !loaderIsSubType(open, bound))

    let nothing = p + 896u64
    let mi = p + 1024u64
    let params = p + 1152u64
    let types = p + 1280u64
    let raw = p + 1408u64
    let actual = p + 1536u64
    let ri = p + 1664u64
    let parent = p + 1792u64
    rawWriteU8(mi + MI_OFF_GENERIC_PARAM_CNT, 1u8)
    rawWriteU64(mi + MI_OFF_GENERIC_PARAMS, params - (mi + MI_OFF_GENERIC_PARAMS))
    rawWriteU64(params, formal)
    rawWriteU64(types, raw)
    rawWriteU64(types + 16u64, 1u64)
    rawWriteU64(raw + 8u64, 1u64)
    rawWriteU64(raw + 16u64, nothing)
    rawWriteU64(actual, actual + 32u64)
    check("Nothing remains a subtype", loaderIsSubType(nothing, bound))
    check("Nothing requires reflection", !loaderCheckMethodActualArgs(mi, types, actual))
    rawWriteU8(bound + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(bound + TI_OFF_REFLECT, ri)
    check("Nothing accepts instance-only bound", loaderCheckMethodActualArgs(mi, types, actual))
    rawWriteU64(bound + TI_OFF_SUPER, parent)
    rawWriteU8(parent + TI_OFF_TYPE, 128u8)
    rawWriteU8(parent + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(parent + TI_OFF_REFLECT, ri + 64u64)
    rawWriteU32(ri + 64u64 + RI_OFF_STAT_METHOD_CNT, 1u32)
    check("Nothing rejects inherited static method", !loaderCheckMethodActualArgs(mi, types, actual))
    rawWriteU64(bound + TI_OFF_SUPER, 0u64)
    rawWriteU64(bound + TI_OFF_VEXT, table)
    rawWriteU32(ed, 0u32)
    rawWriteU64(ed + 8u64, bound)
    rawWriteU64(ed + 16u64, parent)
    rawWriteU64(ed + 24u64, 0u64)
    rawWriteU8(parent + TI_OFF_TYPE, 129u8)
    check("Nothing rejects extended interface static method", !loaderCheckMethodActualArgs(mi, types, actual))

    let box = p + 2048u64
    let boxRi = p + 2176u64
    rawWriteU64(box, p + 2304u64)
    writeCStr(p + 2304u64, "demo:Constraint")
    rawWriteU8(box + TI_OFF_TYPE, 128u8)
    rawWriteU8(box + 12u64, 1u8)
    rawWriteU64(nothing, p + 2368u64)
    writeCStr(p + 2368u64, "Nothing")
    checkEqU64("reflect rejects missing table", loaderGetOrCreateTypeInfoForReflect(box, types), 0u64)
    rawWriteU64(box + TT_OFF_REFLECT_INFO, boxRi)
    checkEqU64("reflect rejects missing declaration", loaderGetOrCreateTypeInfoForReflect(box, types), 0u64)
    rawWriteU64(boxRi + 32u64, open)
    rawWriteU8(open + 9u64, 1u8)
    rawWriteU64(open + 16u64, params)
    checkEqU64("reflect rejects unsatisfied bound", loaderGetOrCreateTypeInfoForReflect(box, types), 0u64)
    rawWriteU64(types + 8u64, !0u64)
    checkEqU64("reflect rejects wrapping slice", loaderGetOrCreateTypeInfoForReflect(box, types), 0u64)
    rawWriteU32(ri + 64u64 + RI_OFF_STAT_METHOD_CNT, 0u32)
    rawWriteU64(raw + 8u64, 2u64)
    rawWriteU64(raw + 24u64, nothing)
    rawWriteU64(types + 8u64, 1u64)
    check("reflect accepts valid slice", loaderGetOrCreateTypeInfoForReflect(box, types) != 0u64)

    let fn = p + 2560u64
    let args = p + 4096u64
    rawWriteU8(fn + TI_OFF_TYPE, 19u8)
    for (i in 0..256) { rawWriteU64(args + UInt64(i) * 8u64, nothing) }
    let large = loaderGetOrCreateTypeInfo(fn, 255u32, args)
    check("255 arguments fit", large != 0u64 && rawReadU8(large + TI_OFF_TYPE_ARGS_NUM) == 255u8)
    checkEqU64("reject 256 before narrowing", loaderGetOrCreateTypeInfo(fn, 256u32, args), 0u64)
    let _ = sysMunmap(p, 16384u64)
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
    testImageFormatAbstraction()
    testPackageInitStateMachine()
    testPackageInitConcurrencyAndCycle()
    testDynamicImageAndPackageLifecycle()
    testMacroLookupCache()
    testOuterIndexOrder()
    testCacheCollisions()
    testTypeInfoManagerAndVmt()
    testReflectRuntimeAndRawData()
    testGenericMetadataBounds()
    println("[rt_loader_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
