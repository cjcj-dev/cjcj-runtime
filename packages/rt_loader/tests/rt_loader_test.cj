// Comprehensive Unit & Live-ELF Integration Test Suite for `rt_loader`
// (`cj_file_header.cj`, `func_desc.cj`, `image_registry.cj`, `elf_image.cj`,
//  `type_info.cj`, `loader_c_api.cj`).

package rt_loader_test

import rt_loader.*
import rt_mem.{rawReadU64, rawWriteU32}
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

    let _ = sysMunmap(page, 4096u64)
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
    let elfHdr = unsafe { CJCJ_MRT_LocateMainMetadataHeader(scratch) }
    checkEqU64("ELF self-discovery == _CJMetadataStart", elfHdr, symHdr)
    let _ = sysMunmap(scratch, 4096u64)

    // GCFlags on real compiled binary
    let gf = cjHeaderGcFlags(symHdr)
    checkEqI32("live binary gcflags OK", cjGcFlagsCheck(gf), CJ_GCFLAGS_OK)

    // Register via C-ABI and verify idempotency
    unsafe { CJCJ_MRT_LibraryOnLoad(symHdr, true) }
    checkEqU64("live image count == 1", unsafe { CJCJ_MRT_GetLiveImageCount() }, 1u64)
    let idxAgain = loaderRegisterImage(symHdr)
    check("duplicate register returns existing slot 0", idxAgain == 0)
    checkEqU64("live image count still 1 after dup", unsafe { CJCJ_MRT_GetLiveImageCount() }, 1u64)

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
    checkEqU64("FindFuncDesc(firstPC) exact", unsafe { CJCJ_MRT_FindFuncDesc(firstPC) }, firstDesc)
    checkEqU64("FindFuncStart(firstPC) exact", unsafe { CJCJ_MRT_FindFuncStart(firstPC) }, firstPC)
    if (firstEnd > firstPC + 1u64) {
        checkEqU64("FindFuncDesc(firstPC+1) interior", unsafe { CJCJ_MRT_FindFuncDesc(firstPC + 1u64) }, firstDesc)
    }
    checkEqU64("FindFuncDesc(0) == 0", unsafe { CJCJ_MRT_FindFuncDesc(0u64) }, 0u64)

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
    check("loaderIsStaticTypeInfo(foundTi) == true", unsafe { CJCJ_MRT_IsStaticTypeInfo(foundTi) })
    check("loaderIsStaticTypeInfo(foundTi+8) == false", !(unsafe { CJCJ_MRT_IsStaticTypeInfo(foundTi + 8u64) }))
    check("loaderIsStaticTypeInfo(0) == false", !(unsafe { CJCJ_MRT_IsStaticTypeInfo(0u64) }))

    // Static GC roots & global init funcs
    check("gc roots table readable", cjImageGcRootCount(symHdr) > 0u64)
    let initCnt = cjImageGlobalInitCount(symHdr)
    check("global init func table readable", initCnt > 0u64)
    if (initCnt > 0u64) {
        check("first global init func non-null", cjImageGlobalInitFunc(symHdr, 0u64) != 0u64)
    }

    // Unload via C-ABI and confirm lookup returns 0
    unsafe { CJCJ_MRT_LibraryUnLoad(symHdr) }
    checkEqU64("live image count == 0 after unload", unsafe { CJCJ_MRT_GetLiveImageCount() }, 0u64)
    checkEqU64("FindFuncDesc after unload == 0", unsafe { CJCJ_MRT_FindFuncDesc(firstPC) }, 0u64)
    check("IsStaticTypeInfo after unload == false", !(unsafe { CJCJ_MRT_IsStaticTypeInfo(foundTi) }))
    check("double unload returns false", !loaderUnregisterImage(symHdr))
}

main(): Int64 {
    testHeaderValidationAndGcFlags()
    testLiveSelfImageAndOracle()
    println("[rt_loader_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
