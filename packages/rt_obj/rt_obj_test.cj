// Comprehensive Executable Unit Test Suite for `cjcj-runtime/packages/rt_obj/`
//
// Compile & run (READ-ONLY SDK `/tmp/v006_reg_sdk/sdk/cangjie` in isolated `/tmp/build_rt_obj`):
//   source /tmp/v006_reg_sdk/sdk/cangjie/envsetup.sh
//   cjc -O2 /root/cj_build/cjcj-runtime/packages/rt_obj/object_header.cj \
//           /root/cj_build/cjcj-runtime/packages/rt_obj/stackmap.cj \
//           /root/cj_build/cjcj-runtime/packages/rt_obj/eh_lsda.cj \
//           /root/cj_build/cjcj-runtime/packages/rt_obj/rt_obj_test.cj \
//       -latomic -o /tmp/build_rt_obj/rt_obj_test && /tmp/build_rt_obj/rt_obj_test

package rt_obj

@FastNative
foreign func memset(s: CPointer<Unit>, c: Int32, n: UIntNative): CPointer<Unit>

// Bitstream encoder used strictly by test setup to synthesize bit-exact `cjmeta_stackmap` blobs.
struct TestBitWriter {
    var buf: CPointer<UInt8> = CPointer<UInt8>()
    var capBytes: Int64 = 0
    var bitLen: UInt32 = 0u32

    static unsafe func create(capBytes: Int64): TestBitWriter {
        var w = TestBitWriter()
        w.buf = LibC.malloc<UInt8>(count: capBytes)
        w.capBytes = capBytes
        memset(CPointer<Unit>(w.buf), 0, UIntNative(capBytes))
        return w
    }

    unsafe func destroy(): Unit {
        if (!buf.isNull()) {
            LibC.free(buf)
        }
    }

    mut unsafe func writeBits64(val: UInt64, width: UInt32): Unit {
        var i: UInt32 = 0u32
        while (i < width) {
            let bit = UInt8((val >> UInt64(i & 63u32)) & 1u64)
            let byteIdx = Int64(bitLen >> 3)
            let bitOff = bitLen & 7u32
            let old = buf.read(byteIdx)
            buf.write(byteIdx, old | (bit << UInt32(bitOff)))
            bitLen += 1u32
            i += 1u32
        }
    }

    mut unsafe func writeVarInt(val: UInt32): Unit {
        if (val <= 11u32) {
            writeBits64(UInt64(val), 4u32)
        } else if (val <= 0xFFu32) {
            writeBits64(12u64, 4u32)
            writeBits64(UInt64(val), 8u32)
        } else if (val <= 0xFFFFu32) {
            writeBits64(13u64, 4u32)
            writeBits64(UInt64(val), 16u32)
        } else if (val <= 0x00FF_FFFFu32) {
            writeBits64(14u64, 4u32)
            writeBits64(UInt64(val), 24u32)
        } else {
            writeBits64(15u64, 4u32)
            writeBits64(UInt64(val), 32u32)
        }
    }
}

var g_passedChecks: Int64 = 0
var g_failedChecks: Int64 = 0

func check(cond: Bool, label: String): Unit {
    if (cond) {
        g_passedChecks += 1
    } else {
        g_failedChecks += 1
        eprintln("FAIL: ${label}")
    }
}

// -----------------------------------------------------------------------------
// 1. ABI Layout & Exact Field Offset Tests (`CangjieRuntimeLayout.h:14-59`)
// -----------------------------------------------------------------------------
unsafe func testAbiLayoutsAndOffsets(): Unit {
    check(OBJECT_HEADER_SIZE == 8, "OBJECT_HEADER_SIZE == 8")
    check(ARRAY_LENGTH_OFFSET == 8, "ARRAY_LENGTH_OFFSET == 8")
    check(ARRAY_HEADER_SIZE == 16, "ARRAY_HEADER_SIZE == 16")
    check(LARGE_ARRAY_INIT_SEGMENT_SIZE == 65536, "LARGE_ARRAY_INIT_SEGMENT_SIZE == 65536")

    check(sizeOf<ObjectState>() == 2, "sizeOf<ObjectState>() == 2")
    check(sizeOf<StateWord>() == 8, "sizeOf<StateWord>() == 8")
    check(sizeOf<WasmObjectHeader>() == 8, "sizeOf<WasmObjectHeader>() == 8")
    check(sizeOf<ArrayHeader>() == 16, "sizeOf<ArrayHeader>() == 16")
    check(sizeOf<TypeInfoRaw>() == 96, "sizeOf<TypeInfoRaw>() == 96")
    check(alignOf<TypeInfoRaw>() == 8, "alignOf<TypeInfoRaw>() == 8")
    check(sizeOf<Wasm32TypeInfoRaw>() == 56, "sizeOf<Wasm32TypeInfoRaw>() == 56")
    check(sizeOf<CompactFuncMapEntryV3>() == 8, "sizeOf<CompactFuncMapEntryV3>() == 8")
    check(sizeOf<MFuncDescELF>() == 32, "sizeOf<MFuncDescELF>() == 32")
    check(sizeOf<MFuncDescMachO>() == 40, "sizeOf<MFuncDescMachO>() == 40")

    // Verify all 18 physical field offsets of 64-bit `TypeInfoRaw` (`MClass.cpp:2268-2288`).
    let tiPtr = LibC.malloc<TypeInfoRaw>(count: 1)
    let rawAddr = tiPtr.toUIntNative()
    memset(CPointer<Unit>(tiPtr), 0, 96)
    var ti = TypeInfoRaw()
    ti.typeInfoName = ptrFromAddr<UInt8>(0x1111_0001)
    ti.typeKind = TYPE_KIND_CLASS
    ti.flag = TYPE_FLAG_HAS_REF_FIELD | TYPE_FLAG_HAS_FINALIZER
    ti.fieldNum = 0x2233u16
    ti.instanceOrComponentSize = 0x4455_6677u32
    ti.gctib = GCTIB_INLINE_SIGN_BIT | 0x05u64
    ti.uuid = 0x89AB_CDEFu32
    ti.align = 8u8
    ti.typeArgsNum = 2u8
    ti.validInheritNum = 0x1234u16
    ti.fieldOffsets = ptrFromAddr<UInt32>(0x2222_0008)
    ti.sourceGenericOrFinalizer = 0x3333_0010u64
    ti.typeArgs = ptrFromAddr<CPointer<TypeInfoRaw>>(0x4444_0018)
    ti.fields = ptrFromAddr<CPointer<TypeInfoRaw>>(0x5555_0020)
    ti.superOrComponent = ptrFromAddr<TypeInfoRaw>(0x6666_0028)
    ti.vExtensionDataStart = ptrFromAddr<CPointer<Unit>>(0x7777_0030)
    ti.mTableDesc = 0x8888_0038u64
    ti.reflectOrEnumInfo = ptrFromAddr<Unit>(0x9999_0040)
    tiPtr.write(0, ti)

    check(ptrFromAddr<UInt64>(rawAddr + TI64_NAME_OFFSET).read(0) == 0x1111_0001u64, "TI64 name@0")
    check(ptrFromAddr<Int8>(rawAddr + TI64_TYPE_OFFSET).read(0) == TYPE_KIND_CLASS, "TI64 type@8")
    check(ptrFromAddr<UInt8>(rawAddr + TI64_FLAG_OFFSET).read(0) == 0x03u8, "TI64 flag@9")
    check(ptrFromAddr<UInt16>(rawAddr + TI64_FIELD_NUM_OFFSET).read(0) == 0x2233u16, "TI64 fieldNum@10")
    check(ptrFromAddr<UInt32>(rawAddr + TI64_INSTANCE_SIZE_OFFSET).read(0) == 0x4455_6677u32, "TI64 instanceSize@12")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_GCTIB_OFFSET).read(0) == (GCTIB_INLINE_SIGN_BIT | 5u64), "TI64 gctib@16")
    check(ptrFromAddr<UInt32>(rawAddr + TI64_UUID_OFFSET).read(0) == 0x89AB_CDEFu32, "TI64 uuid@24")
    check(ptrFromAddr<UInt8>(rawAddr + TI64_ALIGN_OFFSET).read(0) == 8u8, "TI64 align@28")
    check(ptrFromAddr<UInt8>(rawAddr + TI64_TYPE_ARGS_NUM_OFFSET).read(0) == 2u8, "TI64 typeArgsNum@29")
    check(ptrFromAddr<UInt16>(rawAddr + TI64_VALID_INHERIT_NUM_OFFSET).read(0) == 0x1234u16, "TI64 validInheritNum@30")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_FIELD_OFFSETS_OFFSET).read(0) == 0x2222_0008u64, "TI64 fieldOffsets@32")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_SOURCE_GENERIC_OFFSET).read(0) == 0x3333_0010u64, "TI64 sourceGeneric@40")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_TYPE_ARGS_OFFSET).read(0) == 0x4444_0018u64, "TI64 typeArgs@48")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_FIELDS_OFFSET).read(0) == 0x5555_0020u64, "TI64 fields@56")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_SUPER_OFFSET).read(0) == 0x6666_0028u64, "TI64 super@64")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_VEXTENSION_START_OFFSET).read(0) == 0x7777_0030u64, "TI64 vExt@72")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_MTABLE_DESC_OFFSET).read(0) == 0x8888_0038u64, "TI64 mTableDesc@80")
    check(ptrFromAddr<UInt64>(rawAddr + TI64_REFLECT_INFO_OFFSET).read(0) == 0x9999_0040u64, "TI64 reflectInfo@88")
    check(ti.isRef() && ti.isClass() && !ti.isRawArray() && !ti.isWeakRefType(), "TypeInfoRaw kind predicates")
    check(ti.hasRefField() && ti.hasFinalizer(), "TypeInfoRaw flag predicates")
    var arrTi = TypeInfoRaw(); arrTi.typeKind = TYPE_KIND_RAWARRAY
    var weakTi = TypeInfoRaw(); weakTi.typeKind = TYPE_KIND_WEAKREF_CLASS
    check(arrTi.isRawArray() && weakTi.isWeakRefType() && weakTi.isClass(), "TypeInfoRaw RawArray/WeakRef predicates")
    LibC.free(tiPtr)

    // Verify key Wasm32 `Wasm32TypeInfoRaw` (`CjwTI`, 56 B) offsets (`CjWasmRuntime.c:227-251`).
    let wtiPtr = LibC.malloc<Wasm32TypeInfoRaw>(count: 1)
    let wAddr = wtiPtr.toUIntNative()
    var wti = Wasm32TypeInfoRaw()
    wti.typeKind = TYPE_KIND_RAWARRAY
    wti.flag = TYPE_FLAG_HAS_REF_FIELD
    wti.fieldNum = 7u16
    wti.instanceOrComponentSize = 32u32
    wti.gctibPtr32 = 0x1020_3040u32
    wti.uuid = 42u32
    wti.typeArgsNum = 1u8
    wti.fieldOffsetsPtr32 = 0x2000u32
    wti.sourceGenericPtr32 = 0x3000u32
    wti.fieldsPtr32 = 0x4000u32
    wti.superOrComponentPtr32 = 0x5000u32
    wti.reflectInfoPtr32 = 0x6000u32
    wtiPtr.write(0, wti)
    check(ptrFromAddr<Int8>(wAddr + TI32_TYPE_OFFSET).read(0) == TYPE_KIND_RAWARRAY, "TI32 kind@4")
    check(ptrFromAddr<UInt8>(wAddr + TI32_FLAG_OFFSET).read(0) == 1u8, "TI32 flag@5")
    check(ptrFromAddr<UInt16>(wAddr + TI32_FIELD_NUM_OFFSET).read(0) == 7u16, "TI32 fieldNum@6")
    check(ptrFromAddr<UInt32>(wAddr + TI32_INSTANCE_SIZE_OFFSET).read(0) == 32u32, "TI32 size@8")
    check(ptrFromAddr<UInt32>(wAddr + TI32_GCTIB_OFFSET).read(0) == 0x1020_3040u32, "TI32 gctib@12")
    check(ptrFromAddr<UInt8>(wAddr + TI32_TYPE_ARGS_NUM_OFFSET).read(0) == 1u8, "TI32 typeArgNum@21")
    check(ptrFromAddr<UInt32>(wAddr + TI32_FIELD_OFFSETS_OFFSET).read(0) == 0x2000u32, "TI32 offsets@24")
    check(ptrFromAddr<UInt32>(wAddr + TI32_SOURCE_GENERIC_OFFSET).read(0) == 0x3000u32, "TI32 sourceGeneric@28")
    check(ptrFromAddr<UInt32>(wAddr + TI32_FIELDS_OFFSET).read(0) == 0x4000u32, "TI32 fields@36")
    check(ptrFromAddr<UInt32>(wAddr + TI32_SUPER_OFFSET).read(0) == 0x5000u32, "TI32 super@40")
    check(ptrFromAddr<UInt32>(wAddr + TI32_REFLECT_INFO_OFFSET).read(0) == 0x6000u32, "TI32 reflect@52")
    LibC.free(wtiPtr)
}

// -----------------------------------------------------------------------------
// 2. `StateWord` Bitfields & Atomic Release/Acquire Header Publication
// -----------------------------------------------------------------------------
unsafe func testStateWordBitfieldsAndAtomics(): Unit {
    let validTiAddr: UInt64 = 0x0000_7F8A_BCDE_F120u64
    check(StateWord.isValidTypeInfoAddress(validTiAddr), "48-bit 8B-aligned TypeInfo* valid")
    check(!StateWord.isValidTypeInfoAddress(0u64), "null TypeInfo* invalid")
    check(!StateWord.isValidTypeInfoAddress(0x0000_7F8A_BCDE_F124u64), "4B-misaligned TypeInfo* rejected")
    check(!StateWord.isValidTypeInfoAddress(0x0001_0000_0000_0008u64), ">48-bit TypeInfo* rejected")

    let swNormal = StateWord.encode(validTiAddr, false)
    check(swNormal.isValid(), "swNormal.isValid()")
    check(swNormal.typeInfoLow32() == 0xBCDE_F120u32, "swNormal.typeInfoLow32()")
    check(swNormal.typeInfoHigh16() == 0x7F8Au16, "swNormal.typeInfoHigh16()")
    check(swNormal.typeInfoAddr() == validTiAddr, "swNormal.typeInfoAddr()")
    check(swNormal.stateBits() == 0u16, "swNormal.stateBits() == NORMAL(0)")
    check(!swNormal.isInvisible(), "!swNormal.isInvisible()")

    let swInvis = StateWord.encode(validTiAddr, true)
    check(swInvis.typeInfoAddr() == validTiAddr, "swInvis preserves 48b TypeInfo*")
    check(swInvis.stateBits() == OBJECT_STATE_INVISIBLE_BIT, "swInvis stateBits == 1<<2 (0x0004)")
    check(swInvis.isInvisible(), "swInvis.isInvisible()")
    check(swInvis.objectState().isInvisible(), "swInvis.objectState().isInvisible()")
    check(!swInvis.objectState().withInvisible(false).isInvisible(), "ObjectState.withInvisible(false)")
    check(swNormal.objectState().withInvisible(true).isInvisible(), "ObjectState.withInvisible(true)")
    let retagged = swInvis.withTypeInfoAddr(0x0000_1234_5678_9AB0u64)
    check(
        retagged.typeInfoAddr() == 0x0000_1234_5678_9AB0u64 && retagged.isInvisible(),
        "StateWord.withTypeInfoAddr preserves ObjectState"
    )
    check(((swInvis.rawBits >> 50) & 1u64) == 1u64, "INVISIBLE_OBJECT_BIT sits at overall bit 50")

    let wasmHdrOk = WasmObjectHeader(0x0010_2030u32, 0u32)
    let wasmHdrMisaligned = WasmObjectHeader(0x0010_2031u32, 0u32)
    check(wasmHdrOk.isValid() && !wasmHdrMisaligned.isValid(), "WasmObjectHeader.isValid() 4B alignment check")

    let arrHdr = ArrayHeader(swInvis.rawBits, 42)
    check(arrHdr.nativeStateWord().typeInfoAddr() == validTiAddr && arrHdr.length == 42, "ArrayHeader.nativeStateWord()")
    check(ArrayHeader.contentOffset() == 16, "ArrayHeader.contentOffset() == 16")
    check(
        isStructLikeTypeKind(TYPE_KIND_STRUCT) && isStructLikeTypeKind(TYPE_KIND_TUPLE) &&
            isStructLikeTypeKind(TYPE_KIND_ENUM) && !isStructLikeTypeKind(TYPE_KIND_CLASS),
        "isStructLikeTypeKind classification"
    )

    // Verify atomic in-memory publication and halfword `ObjectState` RMW at `+6`.
    let objBuf = LibC.malloc<UInt64>(count: 2)
    let objAddr = objBuf.toUIntNative()
    initObjectHeaderRelease(objAddr, validTiAddr, false)
    let loaded0 = loadStateWordAcquire(objAddr)
    check(loaded0.typeInfoAddr() == validTiAddr && !loaded0.isInvisible(), "initObjectHeaderRelease normal")
    check(!isObjectInvisibleAcquire(objAddr), "!isObjectInvisibleAcquire initially")

    setObjectInvisibleRelease(objAddr, true)
    check(isObjectInvisibleAcquire(objAddr), "isObjectInvisibleAcquire after set(true)")
    let loaded1 = loadStateWordAcquire(objAddr)
    check(loaded1.typeInfoAddr() == validTiAddr && loaded1.isInvisible(), "setObjectInvisibleRelease preserves TypeInfo*")

    setObjectInvisibleRelease(objAddr, false)
    check(!isObjectInvisibleAcquire(objAddr), "!isObjectInvisibleAcquire after set(false)")
    check(loadStateWordAcquire(objAddr).typeInfoAddr() == validTiAddr, "clear invisible preserves TypeInfo*")
    LibC.free(objBuf)

    // Array byte-size calculation & overflow protection (`MArray.inline.h:125-137`).
    check(calculateArrayByteSize(0, 8u32, MAX_MANAGED_ARRAY_BYTES) == 16u64, "0-elem array == 16B header")
    check(calculateArrayByteSize(10, 0u32, MAX_MANAGED_ARRAY_BYTES) == 16u64, "0-width elem array == 16B header")
    check(calculateArrayByteSize(5, 8u32, MAX_MANAGED_ARRAY_BYTES) == 56u64, "5 * 8B + 16B == 56B")
    check(calculateArrayByteSize(-1, 8u32, MAX_MANAGED_ARRAY_BYTES) == MAX_MANAGED_ARRAY_BYTES, "negative len -> sentinel")
    check(
        calculateArrayByteSize(0x2000_0000_0000_0000, 8u32, MAX_MANAGED_ARRAY_BYTES) == MAX_MANAGED_ARRAY_BYTES,
        "overflow len -> sentinel"
    )
}

// -----------------------------------------------------------------------------
// 3. L14 `IsSuperReady` Release/Acquire Publication & Fast Subtype Hierarchy
// -----------------------------------------------------------------------------
unsafe func testL14IsSuperReadyAndSubtyping(): Unit {
    let tis = LibC.malloc<TypeInfoRaw>(count: 6)
    memset(CPointer<Unit>(tis), 0, 96 * 6)
    let baseTi = tis + 0
    let childTi = tis + 1
    let grandChildTi = tis + 2
    let otherTi = tis + 3
    let funcTi = tis + 4
    let closureTi = tis + 5
    var nothingVal = TypeInfoRaw()
    nothingVal.typeKind = TYPE_KIND_NOTHING

    var baseVal = TypeInfoRaw(); baseVal.typeKind = TYPE_KIND_CLASS; baseTi.write(0, baseVal)
    var childVal = TypeInfoRaw(); childVal.typeKind = TYPE_KIND_CLASS; childTi.write(0, childVal)
    var grandVal = TypeInfoRaw(); grandVal.typeKind = TYPE_KIND_CLASS; grandChildTi.write(0, grandVal)
    var otherVal = TypeInfoRaw(); otherVal.typeKind = TYPE_KIND_CLASS; otherTi.write(0, otherVal)
    var fnVal = TypeInfoRaw(); fnVal.typeKind = TYPE_KIND_FUNC; funcTi.write(0, fnVal)
    var closVal = TypeInfoRaw(); closVal.typeKind = TYPE_KIND_CLASS; closureTi.write(0, closVal)

    // Before UUID release, `IsSuperReady` MUST be false!
    check(!typeInfoIsSuperReady(baseTi), "base not super-ready before uuid release")
    check(!typeInfoIsSuperReady(childTi), "child not super-ready before uuid release")

    // Publish Base (`uuid = 100`, `super = null`).
    check(typeInfoPublishSuperBeforeUuid(baseTi, CPointer<TypeInfoRaw>()), "publish Base super=null")
    check(!typeInfoPublishUuidRelease(baseTi, 0u32), "uuid == 0 rejected")
    check(typeInfoPublishUuidRelease(baseTi, 100u32), "publish Base uuid=100")
    check(typeInfoIsSuperReady(baseTi), "Base isSuperReady after uuid release")

    // L14 hard invariant (`TypeInfoManager.cpp:1304`): writing `super` AFTER `uuid` MUST fail!
    check(!typeInfoPublishSuperBeforeUuid(baseTi, otherTi), "mutating super after IsSuperReady rejected!")
    check(!typeInfoPublishUuidRelease(baseTi, 101u32), "re-publishing uuid rejected!")

    // While `childTi` has `super = baseTi` written, before `childTi.uuid` is released
    // concurrent subtype checks MUST NOT observe `childTi <: baseTi` as ready.
    check(typeInfoPublishSuperBeforeUuid(childTi, baseTi), "write child.super before uuid")
    check(!typeInfoIsClassSubTypeFast(childTi, baseTi), "unpublished child (uuid=0) not yet subtype")

    // Release `child`, `grandChild`, `other`, `func`, `closure`.
    check(typeInfoPublishUuidRelease(childTi, 200u32), "publish Child uuid=200")
    check(typeInfoPublishSuperBeforeUuid(grandChildTi, childTi), "publish GrandChild super=Child")
    check(typeInfoPublishUuidRelease(grandChildTi, 300u32), "publish GrandChild uuid=300")
    check(typeInfoPublishUuidRelease(otherTi, 400u32), "publish Other uuid=400")
    check(typeInfoPublishUuidRelease(funcTi, 500u32), "publish Func uuid=500")
    check(typeInfoPublishSuperBeforeUuid(closureTi, funcTi), "publish Closure super=Func")
    check(typeInfoPublishUuidRelease(closureTi, 600u32), "publish Closure uuid=600")

    check(typeInfoIsClassSubTypeFast(baseTi, baseTi), "Base <: Base")
    check(typeInfoIsClassSubTypeFast(childTi, baseTi), "Child <: Base")
    check(typeInfoIsClassSubTypeFast(grandChildTi, childTi), "GrandChild <: Child")
    check(typeInfoIsClassSubTypeFast(grandChildTi, baseTi), "GrandChild <: Base (transitive)")
    check(!typeInfoIsClassSubTypeFast(baseTi, childTi), "!(Base <: Child)")
    check(!typeInfoIsClassSubTypeFast(grandChildTi, otherTi), "!(GrandChild <: Other)")
    check(!typeInfoIsClassSubTypeFast(closureTi, baseTi), "Closure (super=FUNC) not class subtype")

    let nothingPtr = LibC.malloc<TypeInfoRaw>(count: 1)
    nothingPtr.write(0, nothingVal)
    check(typeInfoIsClassSubTypeFast(nothingPtr, baseTi), "Nothing <: Base")
    LibC.free(nothingPtr)
    LibC.free(tis)
}

// -----------------------------------------------------------------------------
// 4. `GCTibSlotStream` Inline 63-Bit & Out-of-Line Multi-Word Bitmap Tests
// -----------------------------------------------------------------------------
unsafe func testGCTibSlotStream(): Unit {
    let base: UIntNative = 0x2000_0008 // payload right after 8-byte header
    // Inline 64-bit GCTib marking slots 0 (+0), 3 (+24), and 62 (+496).
    let inlineWord = GCTIB_INLINE_SIGN_BIT | (1u64 << 0) | (1u64 << 3) | (1u64 << 62)
    var sInline = GCTibSlotStream.fromNativeGCTib(inlineWord, base)
    check(sInline.nextSlotAddr() == base + 0, "inline GCTib slot 0")
    check(sInline.nextSlotAddr() == base + 24, "inline GCTib slot 3")
    check(sInline.nextSlotAddr() == base + 496, "inline GCTib slot 62")
    check(sInline.nextSlotAddr() == 0, "inline GCTib end")

    // Out-of-line `StdGCTib { nBitmapWords = 3, bytes = [0x05, 0x00, 0x80] }` -> bit 0, bit 2, bit 23.
    let stdBuf = LibC.malloc<UInt8>(count: 16)
    memset(CPointer<Unit>(stdBuf), 0, 16)
    CPointer<UInt32>(stdBuf).write(0, 3u32)
    stdBuf.write(4, 0x05u8) // slots 0, 2
    stdBuf.write(5, 0x00u8) // all zero byte skipped
    stdBuf.write(6, 0x80u8) // slot 16 + 7 = 23

    var sStd64 = GCTibSlotStream.fromNativeGCTib(UInt64(stdBuf.toUIntNative()), base)
    check(sStd64.nextSlotAddr() == base + 0 * 8, "StdGCTib64 slot 0")
    check(sStd64.nextSlotAddr() == base + 2 * 8, "StdGCTib64 slot 2")
    check(sStd64.nextSlotAddr() == base + 23 * 8, "StdGCTib64 slot 23")
    check(sStd64.nextSlotAddr() == 0, "StdGCTib64 end")

    // Same `CjwGCTib` layout with Wasm32 4-byte reference slot stride (`CjWasmObjectModel.h:47`).
    var sWasm32 = GCTibSlotStream.fromStdGCTibPtr(stdBuf.toUIntNative(), base, 4)
    check(sWasm32.nextSlotAddr() == base + 0 * 4, "CjwGCTib32 slot 0")
    check(sWasm32.nextSlotAddr() == base + 2 * 4, "CjwGCTib32 slot 2")
    check(sWasm32.nextSlotAddr() == base + 23 * 4, "CjwGCTib32 slot 23")
    check(sWasm32.nextSlotAddr() == 0, "CjwGCTib32 end")
    LibC.free(stdBuf)
}

// -----------------------------------------------------------------------------
// 5. `cjmeta_funcmap3` PC-Relative Decode & Binary Search (`findFuncRangeByPC`)
// -----------------------------------------------------------------------------
unsafe func testCompactFuncMap3(): Unit {
    // Allocate a contiguous fake image arena holding simulated code, descriptors, and `cjmeta_funcmap3` entries.
    let arena = LibC.malloc<UInt8>(count: 4096)
    memset(CPointer<Unit>(arena), 0, 4096)
    let baseAddr = arena.toUIntNative()

    // Simulated functions at +256 (size 64: [256, 320)), +512 (size 128: [512, 640)), +1024 (size 48: [1024, 1072)).
    // Note gap [320, 512) simulates native code that MUST NOT match any managed function!
    let desc0 = ptrFromAddr<MFuncDescELF>(baseAddr + 2048)
    let desc1 = ptrFromAddr<MFuncDescELF>(baseAddr + 2080)
    let desc2 = ptrFromAddr<MFuncDescELF>(baseAddr + 2112)
    let fakeStackMapAddr = baseAddr + 3000
    let fakeEhTableAddr = baseAddr + 3200

    var d0 = MFuncDescELF()
    d0.codeSize = 64u32
    d0.stackMapRel = Int32(Int64(fakeStackMapAddr) - Int64(desc0.toUIntNative()))
    d0.ehTableRel = Int32(Int64(fakeEhTableAddr) - Int64(desc0.toUIntNative() + 24))
    d0.returnPollFlag = FUNCDESC_FLAG_HAS_RETURN_POLL
    desc0.write(0, d0)

    var d1 = MFuncDescELF(); d1.codeSize = 128u32; desc1.write(0, d1)
    var d2 = MFuncDescELF(); d2.codeSize = 48u32; desc2.write(0, d2)

    check(funcDescGetStackMapAddr(desc0) == fakeStackMapAddr, "MFuncDesc stackMap DataRefOffset32")
    check(funcDescGetEhTableAddrELF(desc0) == fakeEhTableAddr, "MFuncDesc ehTable DataRefOffset32")

    let entries = ptrFromAddr<CompactFuncMapEntryV3>(baseAddr + 2560)
    let e0Addr = (entries + 0).toUIntNative()
    let e1Addr = (entries + 1).toUIntNative()
    let e2Addr = (entries + 2).toUIntNative()
    entries.write(0, CompactFuncMapEntryV3(
        Int32(Int64(baseAddr + 256) - Int64(e0Addr)),
        Int32(Int64(desc0.toUIntNative()) - Int64(e0Addr))
    ))
    entries.write(1, CompactFuncMapEntryV3(
        Int32(Int64(baseAddr + 512) - Int64(e1Addr)),
        Int32(Int64(desc1.toUIntNative()) - Int64(e1Addr))
    ))
    entries.write(2, CompactFuncMapEntryV3(
        Int32(Int64(baseAddr + 1024) - Int64(e2Addr)),
        Int32(Int64(desc2.toUIntNative()) - Int64(e2Addr))
    ))

    let ranges = LibC.malloc<ResolvedFuncRange>(count: 3)
    ranges.write(0, decodeCompactFuncEntryV3(entries + 0))
    ranges.write(1, decodeCompactFuncEntryV3(entries + 1))
    ranges.write(2, decodeCompactFuncEntryV3(entries + 2))

    check(ranges.read(0).startPC == baseAddr + 256 && ranges.read(0).endPC == baseAddr + 320, "V3 decode func 0")
    check(ranges.read(1).startPC == baseAddr + 512 && ranges.read(1).endPC == baseAddr + 640, "V3 decode func 1")
    check(ranges.read(2).startPC == baseAddr + 1024 && ranges.read(2).endPC == baseAddr + 1072, "V3 decode func 2")

    // Exact start, interior, return-PC boundary (`endPC`), and native-gap miss checks.
    check(findFuncRangeByPC(ranges, 3u32, baseAddr + 256, false).descAddr == desc0.toUIntNative(), "PC at func0 start")
    check(!findFuncRangeByPC(ranges, 3u32, baseAddr + 320, false).isValid(), "direct PC at func0 end misses")
    check(
        findFuncRangeByPC(ranges, 3u32, baseAddr + 320, true).descAddr == desc0.toUIntNative(),
        "return PC at func0 end resolves to func0 via pc-1"
    )
    check(!findFuncRangeByPC(ranges, 3u32, baseAddr + 400, false).isValid(), "native gap [320,512) misses")
    check(findFuncRangeByPC(ranges, 3u32, baseAddr + 600, false).descAddr == desc1.toUIntNative(), "interior func1 hit")
    check(findFuncRangeByPC(ranges, 3u32, baseAddr + 1071, false).descAddr == desc2.toUIntNative(), "last byte func2 hit")
    check(!findFuncRangeByPC(ranges, 3u32, baseAddr + 1200, false).isValid(), "above maxPC misses")

    LibC.free(ranges)
    LibC.free(arena)
}

// -----------------------------------------------------------------------------
// 6. `VarInt`, L7 Single-Pass `findRow`, and Plain + WAH `StackSlotStream`
// -----------------------------------------------------------------------------
unsafe func testVarIntAndStackMapFindRowAndBitmaps(): Unit {
    // 6a. Back-to-back VarInt decoding across unaligned bit offsets for all 5 tag classes.
    var vw = TestBitWriter.create(64)
    vw.writeBits64(0b101u64, 3u32)        // 3-bit unaligned prefix!
    vw.writeVarInt(0u32)                  // tag 0 (4b)
    vw.writeVarInt(11u32)                 // tag 11 (4b)
    vw.writeVarInt(12u32)                 // tag 12 (12b)
    vw.writeVarInt(0xABu32)               // tag 12 (12b)
    vw.writeVarInt(0xBEEFu32)             // tag 13 (20b)
    vw.writeVarInt(0x5A_6B7Cu32)          // tag 14 (28b)
    vw.writeVarInt(0xDEAD_BEEFu32)        // tag 15 (36b)

    var cur = BitsCursor(vw.buf, 3u32)
    let v0 = decodeVarInt(cur); cur = cur.next(v0.bitLen)
    let v1 = decodeVarInt(cur); cur = cur.next(v1.bitLen)
    let v2 = decodeVarInt(cur); cur = cur.next(v2.bitLen)
    let v3 = decodeVarInt(cur); cur = cur.next(v3.bitLen)
    let v4 = decodeVarInt(cur); cur = cur.next(v4.bitLen)
    let v5 = decodeVarInt(cur); cur = cur.next(v5.bitLen)
    let v6 = decodeVarInt(cur); cur = cur.next(v6.bitLen)
    check(v0.value == 0u32 && v0.bitLen == 4u32, "VarInt 0 (4b)")
    check(v1.value == 11u32 && v1.bitLen == 4u32, "VarInt 11 (4b)")
    check(v2.value == 12u32 && v2.bitLen == 12u32, "VarInt 12 (12b)")
    check(v3.value == 0xABu32 && v3.bitLen == 12u32, "VarInt 0xAB (12b)")
    check(v4.value == 0xBEEFu32 && v4.bitLen == 20u32, "VarInt 0xBEEF (20b)")
    check(v5.value == 0x5A_6B7Cu32 && v5.bitLen == 28u32, "VarInt 0x5A6B7C (28b)")
    check(v6.value == 0xDEAD_BEEFu32 && v6.bitLen == 36u32, "VarInt 0xDEADBEEF (36b)")
    vw.destroy()

    // 6b. Empty `StackMapTable` returns `ZERO_ENTRIES`.
    var ew = TestBitWriter.create(32)
    ew.writeVarInt(0u32) // recordNum = 0
    ew.writeVarInt(2u32); ew.writeVarInt(2u32); ew.writeVarInt(2u32); ew.writeVarInt(2u32)
    ew.writeVarInt(0u32) // padding = 0
    let emptyTbl = StackMapTableView.decode(BitsCursor(ew.buf, 0u32), STACKMAP_FORMAT_PURE, false)
    check(
        emptyTbl.findRow(0x1000, 0x1010).status == STACKMAP_LOOKUP_ZERO_ENTRIES,
        "empty StackMapTable -> ZERO_ENTRIES"
    )
    ew.destroy()

    // 6c. Full end-to-end WAH-compressed + OOP-slot + StackPtr `cjmeta_stackmap` blob!
    var sm = TestBitWriter.create(512)
    // FramePrologue: frameSize=64, slotFormat=(COMPRESSED | OOP_SLOT)=3, calleeSaved=0b10101 (regs 0,2,4 -> offsets 1,2,3)
    sm.writeVarInt(64u32)
    sm.writeVarInt(STACKMAP_COMPRESSED_BIT | STACKMAP_OOP_SLOT_BIT)
    sm.writeVarInt(0b1_0101u32)
    sm.writeVarInt(1u32) // reg 0 -> slot 1
    sm.writeVarInt(2u32) // reg 2 -> slot 2
    sm.writeVarInt(3u32) // reg 4 -> slot 3

    // StackMapTable header (hasStackPointerMap=true, hasOopSlot=true):
    // 5 rows at PC offsets [0x10, 0x24, 0x38, 0x50, 0x7C].
    // Column widths: reg=2, slot=2, line=3, derived=2, stackReg=2, stackSlot=2, oopReg=2, oopSlot=2, pad=3.
    sm.writeVarInt(5u32)
    sm.writeVarInt(2u32); sm.writeVarInt(2u32); sm.writeVarInt(3u32); sm.writeVarInt(2u32)
    sm.writeVarInt(2u32); sm.writeVarInt(2u32); sm.writeVarInt(2u32); sm.writeVarInt(2u32)
    sm.writeVarInt(3u32)
    sm.writeBits64(0b111u64, 3u32) // 3 padding bits

    let pcs: VArray<UInt32, $5> = [0x10u32, 0x24u32, 0x38u32, 0x50u32, 0x7Cu32]
    // Row 0: reg=1, slot=1, line=1, derived=0, sReg=0, sSlot=0, oReg=0, oSlot=0
    sm.writeBits64(UInt64(pcs[0]), 32u32); sm.writeBits64(1u64, 2u32); sm.writeBits64(1u64, 2u32)
    sm.writeBits64(1u64, 3u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)
    sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)
    // Row 1: reg=2, slot=2, line=2, derived=1, sReg=1, sSlot=1, oReg=1, oSlot=2
    sm.writeBits64(UInt64(pcs[1]), 32u32); sm.writeBits64(2u64, 2u32); sm.writeBits64(2u64, 2u32)
    sm.writeBits64(2u64, 3u32); sm.writeBits64(1u64, 2u32); sm.writeBits64(1u64, 2u32)
    sm.writeBits64(1u64, 2u32); sm.writeBits64(1u64, 2u32); sm.writeBits64(2u64, 2u32)
    // Row 2: reg=1, slot=2, line=3, derived=3, sReg=0, sSlot=2, oReg=2, oSlot=1
    sm.writeBits64(UInt64(pcs[2]), 32u32); sm.writeBits64(1u64, 2u32); sm.writeBits64(2u64, 2u32)
    sm.writeBits64(3u64, 3u32); sm.writeBits64(3u64, 2u32); sm.writeBits64(0u64, 2u32)
    sm.writeBits64(2u64, 2u32); sm.writeBits64(2u64, 2u32); sm.writeBits64(1u64, 2u32)
    // Row 3 & Row 4:
    sm.writeBits64(UInt64(pcs[3]), 32u32); sm.writeBits64(2u64, 2u32); sm.writeBits64(1u64, 2u32)
    sm.writeBits64(4u64, 3u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)
    sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)

    sm.writeBits64(UInt64(pcs[4]), 32u32); sm.writeBits64(1u64, 2u32); sm.writeBits64(1u64, 2u32)
    sm.writeBits64(5u64, 3u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)
    sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32); sm.writeBits64(0u64, 2u32)

    // RegTable: 2 records, 33-bit width (x86_64 GPRs + RIP@16 + XMM15@32!)
    sm.writeVarInt(2u32)
    sm.writeVarInt(33u32)
    // Record 0 (idx 1): RAX (bit 0) + RBX (bit 3) -> 2 slots
    sm.writeBits64((1u64 << 0) | (1u64 << 3), 33u32)
    // Record 1 (idx 2): R15 (bit 15) + RIP (bit 16, ignored) + XMM15 (bit 32, 2 slots) -> 3 slots
    sm.writeBits64((1u64 << 15) | (1u64 << 16) | (1u64 << 32), 33u32)

    // SlotTable (WAH compressed!): 2 records, baseOffBitsLen=8 (signed Int8), bitMapBitsLen=48.
    sm.writeVarInt(2u32)
    sm.writeVarInt(8u32)
    sm.writeVarInt(48u32)

    // Slot Record 0 (idx 1): baseOffset = -16 (0xF0), literal chunk (`1` + 31 bits `0b10101` -> slots 0, 2, 4)
    //   followed by zero-padding run (`0` + `0` + VarInt(0) = 6 bits) + 10 zero pad bits = 48 bits total!
    sm.writeBits64(0xF0u64, 8u32)
    sm.writeBits64(1u64, 1u32)            // literal tag
    sm.writeBits64(0b1_0101u64, 31u32)    // bits 0, 2, 4 set
    sm.writeBits64(0u64, 1u32)            // run tag
    sm.writeBits64(0u64, 1u32)            // zeros
    sm.writeBits64(0u64, 4u32)            // VarInt(0) => padding stop!
    sm.writeBits64(0u64, 10u32)           // remaining pad bits to reach 48

    // Slot Record 1 (idx 2): baseOffset = -24 (0xE8),
    //   - WAH run of zeros: `0` + `0` + VarInt(2) (skips 2 * 31 = 62 slots! 6 bits)
    //   - WAH run of ones:  `0` + `1` + VarInt(1) (marks 1 * 31 = 31 consecutive slots [62..92]! 6 bits)
    //   - WAH literal:      `1` + 31 bits `(1 << 0) | (1 << 30)` (marks slots 93 and 123! 32 bits)
    //   - Trailing 4 bits (< 5 bits => padding stop! 6 + 6 + 32 + 4 = 48 bits!)
    sm.writeBits64(0xE8u64, 8u32)
    sm.writeBits64(0u64, 1u32); sm.writeBits64(0u64, 1u32); sm.writeVarInt(2u32) // 62 zeros
    sm.writeBits64(0u64, 1u32); sm.writeBits64(1u64, 1u32); sm.writeVarInt(1u32) // 31 ones
    sm.writeBits64(1u64, 1u32); sm.writeBits64((1u64 << 0) | (1u64 << 30), 31u32)
    sm.writeBits64(0u64, 4u32)

    // LineNumTable: 5 records, 10 bits each: [101, 205, 309, 412, 515]
    sm.writeVarInt(5u32)
    sm.writeVarInt(10u32)
    sm.writeBits64(101u64, 10u32)
    sm.writeBits64(205u64, 10u32)
    sm.writeBits64(309u64, 10u32)
    sm.writeBits64(412u64, 10u32)
    sm.writeBits64(515u64, 10u32)

    // DerivedPtrTable: 3 records (regBits=2, slotBits=2)
    // Row 1 starts at derivedIdx=1, Row 2 starts at derivedIdx=3 => Row 1 owns `3 - 1 = 2` derived rows!
    sm.writeVarInt(3u32)
    sm.writeBits64(1u64, 2u32); sm.writeBits64(2u64, 2u32)
    sm.writeBits64(2u64, 2u32); sm.writeBits64(1u64, 2u32)
    sm.writeBits64(1u64, 2u32); sm.writeBits64(1u64, 2u32)

    // Verify prologue & `findRow` boundary/interior cases.
    let startPC: UIntNative = 0x40_0000
    let prologue = FramePrologueView.decode(sm.buf)
    check(prologue.frameSize == 64u32, "prologue.frameSize == 64")
    check(prologue.savedRegCount == 3u32 && prologue.savedAboveFrameHead == 2u32, "prologue savedRegCount/aboveHead")
    var pStream = prologue.regStream()
    let r0 = pStream.next(); let r1 = pStream.next(); let r2 = pStream.next(); let rEnd = pStream.next()
    check(r0.valid && r0.regIdx == 0u32 && r0.slotOffset == 1u32, "prologue reg 0 -> off 1")
    check(r1.valid && r1.regIdx == 2u32 && r1.slotOffset == 2u32, "prologue reg 2 -> off 2")
    check(r2.valid && r2.regIdx == 4u32 && r2.slotOffset == 3u32, "prologue reg 4 -> off 3")
    check(!rEnd.valid, "prologue stream end")

    // Verify AArch64 frame-record vs callee-saved offset helper (`AArch64FrameLayout.h:25-36`).
    check(aarch64CalleeSavedByteOffset(AARCH64_CALLEE_SAVED_LR, 1u32, -8) == 8, "AArch64 LR always +8 on Darwin")
    check(aarch64CalleeSavedByteOffset(0u32, 1u32, -8) == -8, "AArch64 x19 -8 on Darwin")
    check(aarch64CalleeSavedByteOffset(0u32, 2u32, 8) == 16, "AArch64 x19 +16 on ELF")
    check(aarch64ManagedCallerSP(0x1000, 3u32, false) == 0x1000 + 16 + 4 * 8, "AArch64 ELF even-padded caller SP")
    check(aarch64ManagedCallerSP(0x1000, 3u32, true) == 0x1000 + 16, "AArch64 Darwin caller SP == fp+16")

    let smTbl = StackMapTableView.decode(prologue.nextTable, prologue.slotFormat, true)
    check(smTbl.findRow(startPC, startPC + 0x08).status == STACKMAP_LOOKUP_PC_MISS, "findRow below left misses")
    check(smTbl.findRow(startPC, startPC + 0x90).status == STACKMAP_LOOKUP_PC_MISS, "findRow above right misses")
    check(smTbl.findRow(startPC, startPC + 0x30).status == STACKMAP_LOOKUP_PC_MISS, "findRow interior gap misses")
    check(smTbl.findRow(startPC, startPC + 0x10).row == 0u32, "findRow first row (0)")
    check(smTbl.findRow(startPC, startPC + 0x24).row == 1u32, "findRow row 1")
    check(smTbl.findRow(startPC, startPC + 0x38).row == 2u32, "findRow middle row (2)")
    check(smTbl.findRow(startPC, startPC + 0x50).row == 3u32, "findRow row 3")
    check(smTbl.findRow(startPC, startPC + 0x7C).row == 4u32, "findRow last row (4)")

    // Full in-place decode of Row 1 (`PC = startPC + 0x24`).
    let e1 = decodeFrameEntryInPlace(sm.buf, startPC, startPC + 0x24, true, true)
    check(e1.isValid() && e1.row == 1u32, "decodeFrameEntryInPlace row 1 valid")
    check(e1.lineNumber() == 205u32, "row 1 lineNumber == 205")
    check(e1.derivedPtrRows == 2u32, "row 1 derivedPtrRows == 2 (3 - 1)")
    let dp0 = e1.derived.getPair(0u32)
    let dp1 = e1.derived.getPair(1u32)
    check(dp0.regIdx == 1u32 && dp0.slotIdx == 2u32, "DerivedPtrTable pair 0 == (1, 2)")
    check(dp1.regIdx == 2u32 && dp1.slotIdx == 1u32, "DerivedPtrTable pair 1 == (2, 1)")
    check(countX86RegRootSlots(e1.baseRegBits()) == 3u32, "row 1 x86 33b reg mask -> R15(1) + XMM15(2) = 3 slots (RIP skipped)")
    check(countX86RegRootSlots(e1.oopRegBits()) == 2u32, "row 1 oopRegBits -> RAX(1) + RBX(1) = 2 slots")

    // Verify Slot Record 0 (`e1.stackSlotRow`: baseOffset = -16, literal bits 0, 2, 4).
    let fp: UIntNative = 0x8000_0000
    var ss0 = e1.stackSlotRow.stream(fp, 8)
    check(ss0.nextSlotAddr() == fp - 16 - 0 * 8, "WAH literal slot 0")
    check(ss0.nextSlotAddr() == fp - 16 - 2 * 8, "WAH literal slot 2")
    check(ss0.nextSlotAddr() == fp - 16 - 4 * 8, "WAH literal slot 4")
    check(ss0.nextSlotAddr() == 0, "WAH literal padding stop")

    // Verify Slot Record 1 (`e1.baseSlotRow`: baseOffset = -24, 62 zeros + 31 ones [62..92] + literal {93, 123}).
    var ss1 = e1.baseSlotRow.stream(fp, 8)
    let firstOne = ss1.nextSlotAddr()
    check(firstOne == fp - 24 - 62 * 8, "WAH 62-zero skip + first of 31-ones run at slot 62")
    var onesVisited: UInt32 = 1u32
    var lastOne = firstOne
    while (onesVisited < 31u32) {
        let nxt = ss1.nextSlotAddr()
        lastOne = nxt
        onesVisited += 1u32
    }
    check(lastOne == fp - 24 - 92 * 8, "WAH 31-ones run ends at slot 92")
    check(ss1.nextSlotAddr() == fp - 24 - 93 * 8, "WAH post-run literal bit 0 at slot 93")
    check(ss1.nextSlotAddr() == fp - 24 - 123 * 8, "WAH post-run literal bit 30 at slot 123")
    check(ss1.nextSlotAddr() == 0, "WAH <5 trailing bits stop")
    check(e1.baseSlotRow.countSlots(8) == 33u32, "WAH total slots == 31 + 2 = 33")

    // Verify freestanding scalar `rtStackMapDecodePrologue` & `rtStackMapDecodeLineNum` entrypoints.
    let outRegs = LibC.malloc<UInt32>(count: 8)
    let outOffs = LibC.malloc<UInt32>(count: 8)
    let savedCnt = rtStackMapDecodePrologue(sm.buf, outRegs, outOffs, 8u32)
    check(savedCnt == 3u32, "rtStackMapDecodePrologue count == 3")
    check(outRegs.read(0) == 0u32 && outOffs.read(0) == 1u32, "rtStackMapDecodePrologue pair 0 == (0,1)")
    check(outRegs.read(1) == 2u32 && outOffs.read(1) == 2u32, "rtStackMapDecodePrologue pair 1 == (2,2)")
    check(outRegs.read(2) == 4u32 && outOffs.read(2) == 3u32, "rtStackMapDecodePrologue pair 2 == (4,3)")
    check(rtStackMapDecodePrologue(CPointer<UInt8>(), outRegs, outOffs, 8u32) == 0u32, "rtStackMapDecodePrologue null -> 0")
    LibC.free(outOffs)
    LibC.free(outRegs)

    check(rtStackMapDecodeLineNum(sm.buf, startPC, startPC + 0x10, true) == 101u32, "rtStackMapDecodeLineNum row 0 == 101")
    check(rtStackMapDecodeLineNum(sm.buf, startPC, startPC + 0x24, true) == 205u32, "rtStackMapDecodeLineNum row 1 == 205")
    check(rtStackMapDecodeLineNum(sm.buf, startPC, startPC + 0x7C, true) == 515u32, "rtStackMapDecodeLineNum row 4 == 515")
    check(rtStackMapDecodeLineNum(sm.buf, startPC, startPC + 0x30, true) == 0u32, "rtStackMapDecodeLineNum miss -> 0")
    check(rtStackMapDecodeLineNum(CPointer<UInt8>(), startPC, startPC + 0x10, true) == 0u32, "rtStackMapDecodeLineNum null -> 0")
    sm.destroy()

    // 6d. Uncompressed plain `SlotTableView` (>32-bit multi-chunk bitmap, `slotFormat = 0`).
    var plain = TestBitWriter.create(64)
    plain.writeVarInt(1u32)  // 1 record
    plain.writeVarInt(16u32) // 16-bit signed baseOffset
    plain.writeVarInt(40u32) // 40-bit uncompressed bitmap (chunk 0: 32b, chunk 1: 8b)
    plain.writeBits64(0xFFC0u64, 16u32) // -64
    plain.writeBits64((1u64 << 0) | (1u64 << 31), 32u32)
    plain.writeBits64(1u64 << 7, 8u32) // slot 32 + 7 = 39
    let plainSlots = SlotTableView.decode(BitsCursor(plain.buf, 0u32), STACKMAP_FORMAT_PURE)
    let pRow = plainSlots.getBorrowedRow(0u32)
    check(pRow.baseOffset == -64i32 && !pRow.compressed, "plain 16-bit signed baseOffset == -64")
    var ps = pRow.stream(fp, 8)
    check(ps.nextSlotAddr() == fp - 64 - 0 * 8, "plain bitmap slot 0")
    check(ps.nextSlotAddr() == fp - 64 - 31 * 8, "plain bitmap slot 31")
    check(ps.nextSlotAddr() == fp - 64 - 39 * 8, "plain bitmap slot 39 (second chunk)")
    check(ps.nextSlotAddr() == 0, "plain bitmap end")
    plain.destroy()
}

// -----------------------------------------------------------------------------
// 7. `eh_lsda.cj` ULEB128/SLEB128 (>32-bit UB Regression) & DWARF LSDA Scan
// -----------------------------------------------------------------------------
unsafe func testEhLsdaScanner(): Unit {
    let buf = LibC.malloc<UInt8>(count: 256)
    memset(CPointer<Unit>(buf), 0, 256)

    // 7a. 64-bit ULEB128 value `0x1_2345_6789` (> 2^32; triggers 32-bit signed shift UB in C++ `EhTable.cpp:60`!).
    var v: UInt64 = 0x1_2345_6789u64
    var n: Int64 = 0
    while (true) {
        var b = UInt8(v & 0x7Fu64)
        v >>= 7
        if (v != 0u64) { b = b | 0x80u8 }
        buf.write(n, b)
        n += 1
        if (v == 0u64) { break }
    }
    let uDec = readUleb128(buf, buf + n)
    check(uDec.valid && uDec.value == 0x1_2345_6789u64, "64-bit ULEB128 >= 2^32 decodes without 32b truncation")

    // Malformed 11-byte ULEB128 MUST fail cleanly (`valid == false`).
    var k: Int64 = 0
    while (k < 11) {
        buf.write(k, 0x80u8)
        k += 1
    }
    buf.write(11, 0x01u8)
    check(!readUleb128(buf, buf + 12).valid, "malformed 11-byte ULEB128 rejected")

    // Negative SLEB128 (-12345 -> bytes [0xC7, 0x9F, 0x7F]).
    buf.write(0, 0xC7u8); buf.write(1, 0x9Fu8); buf.write(2, 0x7Fu8)
    let sDec = readSleb128(buf, buf + 3)
    check(sDec.valid && sDec.value == -12345, "SLEB128 -12345")

    // 7b. Synthesize a real DWARF LSDA table (`TTYPE_ENC_ABS_PTR = 0`) with:
    //   - Call site 0 `[0x10, 0x20)`: landingPad `+0x80`, actionEntry `1` -> catches `BaseExc` (`typeIdx = 1`)
    //   - Call site 1 `[0x30, 0x40)`: landingPad `+0x98`, actionEntry `0` -> cleanup-only (`finally`)!
    let tis = LibC.malloc<TypeInfoRaw>(count: 3)
    memset(CPointer<Unit>(tis), 0, 96 * 3)
    let baseExc = tis + 0
    let subExc = tis + 1
    let unrelatedExc = tis + 2
    var t0 = TypeInfoRaw(); t0.typeKind = TYPE_KIND_CLASS; baseExc.write(0, t0)
    var t1 = TypeInfoRaw(); t1.typeKind = TYPE_KIND_CLASS; subExc.write(0, t1)
    var t2 = TypeInfoRaw(); t2.typeKind = TYPE_KIND_CLASS; unrelatedExc.write(0, t2)
    typeInfoPublishUuidRelease(baseExc, 10u32)
    typeInfoPublishSuperBeforeUuid(subExc, baseExc)
    typeInfoPublishUuidRelease(subExc, 11u32)
    typeInfoPublishUuidRelease(unrelatedExc, 12u32)

    memset(CPointer<Unit>(buf), 0, 256)
    // Align `exceptionTypeStart` at `buf + 64` so 8-byte `ABS_PTR` slot `buf + 56` (`index = 1`) is naturally aligned.
    // LSDA layout starting at `buf + 0`:
    //   +0: lpStartEncoding = 0xFF (omit)
    //   +1: ttypeEncoding   = 0x00 (ABS_PTR)
    //   +2: classInfoOffset = 61 (ULEB128 -> curPtr becomes +3, exceptionTypeStart = 3 + 61 = 64!)
    //   +3: callSiteEncoding = 0x01 (ULEB128)
    //   +4: callSiteTableLength = 8 (ULEB128 -> callSiteTable = [+5 .. +13), actionTableStart = +13)
    //   +5..+8:  CallSite 0: start=0x10, len=0x10, lp=0x80 (2B ULEB: 0x80, 0x01 -> total 9B so csLen=9!)
    buf.write(0, TTYPE_ENC_OMIT)
    buf.write(1, TTYPE_ENC_ABS_PTR)
    buf.write(2, 61u8) // exceptionTypeStart = (buf + 3) + 61 = buf + 64
    buf.write(3, CALLSITE_ENC_ULEB128)
    buf.write(4, 10u8) // 10 bytes of call-site entries `[+5 .. +15)`
    // CallSite 0 (5 bytes): start=0x10, len=0x10, lp=0x80 (0x80, 0x01), action=1
    buf.write(5, 0x10u8)
    buf.write(6, 0x10u8)
    buf.write(7, 0x80u8); buf.write(8, 0x01u8)
    buf.write(9, 0x01u8)
    // CallSite 1 (5 bytes): start=0x30, len=0x10, lp=0x98 (0x98, 0x01), action=0 (cleanup!)
    buf.write(10, 0x30u8)
    buf.write(11, 0x10u8)
    buf.write(12, 0x98u8); buf.write(13, 0x01u8)
    buf.write(14, 0x00u8)
    // Action Table at `+15`: entry 1 -> typeIndex = 1 (SLEB 0x01), nextOffset = 0 (SLEB 0x00)
    buf.write(15, 0x01u8)
    buf.write(16, 0x00u8)
    // TType Table reverse-indexed from `buf + 64`: index 1 is at `buf + 64 - 8 = buf + 56`!
    ptrFromAddr<UInt64>(buf.toUIntNative() + 56).write(0, UInt64(baseExc.toUIntNative()))

    let fnStart: UIntNative = 0x50_0000
    // Throwing `subExc` at `returnPC = fnStart + 0x18` (`ipOffset = 0x17` in `[0x10, 0x20)`) MUST catch!
    let hitCatch = scanEhTable(buf, fnStart, fnStart + 0x18, subExc)
    check(
        hitCatch.isCaught && hitCatch.hasLandingPad && hitCatch.typeIndex == 1u64 &&
            hitCatch.landingPad == fnStart + 0x80,
        "LSDA catches subclass exception at landingPad +0x80"
    )

    // Throwing `unrelatedExc` at CallSite 0 MUST NOT match `baseExc`.
    let missCatch = scanEhTable(buf, fnStart, fnStart + 0x18, unrelatedExc)
    check(!missCatch.isCaught && !missCatch.hasLandingPad, "LSDA rejects non-matching exception type")

    // Throwing `unrelatedExc` at CallSite 1 (`returnPC = fnStart + 0x35`, `action = 0`) hits cleanup epilogue!
    let hitCleanup = scanEhTable(buf, fnStart, fnStart + 0x35, unrelatedExc)
    check(
        hitCleanup.hasLandingPad && !hitCleanup.isCaught && hitCleanup.landingPad == fnStart + 0x98,
        "LSDA actionEntry==0 yields cleanup landingPad +0x98"
    )

    LibC.free(tis)
    LibC.free(buf)
}

unsafe func testPureCangjieAbiRtObjEntrypoints(): Unit {
    let tis = LibC.malloc<TypeInfoRaw>(count: 4)
    memset(CPointer<Unit>(tis), 0, 4 * TI64_TOTAL_SIZE)
    let tiSuper = tis + 0
    let tiClass = tis + 1
    let tiFunc = tis + 2
    let tiClosure = tis + 3

    let nameBuf = LibC.malloc<UInt8>(count: 8)
    nameBuf.write(0, 68u8) // 'D'
    nameBuf.write(1, 0u8)
    let argsBuf = LibC.malloc<CPointer<TypeInfoRaw>>(count: 2)
    argsBuf.write(0, tiSuper)

    var s = TypeInfoRaw()
    s.typeKind = TYPE_KIND_CLASS
    tiSuper.write(0, s)

    var c = TypeInfoRaw()
    c.typeInfoName = nameBuf
    c.typeKind = TYPE_KIND_CLASS
    c.typeArgs = argsBuf
    c.superOrComponent = tiSuper
    tiClass.write(0, c)

    var f = TypeInfoRaw()
    f.typeKind = TYPE_KIND_FUNC
    tiFunc.write(0, f)

    var cl = TypeInfoRaw()
    cl.typeKind = TYPE_KIND_CLASS
    cl.superOrComponent = tiFunc
    tiClosure.write(0, cl)

    let objBuf = LibC.malloc<UInt64>(count: 2)
    initObjectHeaderRelease(objBuf.toUIntNative(), UInt64(tiClass.toUIntNative()), false)

    let objPtr = CPointer<Unit>(objBuf)
    let classPtr = CPointer<Unit>(tiClass)
    let superPtr = CPointer<Unit>(tiSuper)
    let funcPtr = CPointer<Unit>(tiFunc)
    let closurePtr = CPointer<Unit>(tiClosure)

    check(rtObjGetObjClass(objPtr).toUIntNative() == tiClass.toUIntNative(), "rtObjGetObjClass decodes tiClass")
    check(rtObjGetTypeForAny(objPtr).toUIntNative() == tiClass.toUIntNative(), "rtObjGetTypeForAny decodes tiClass")
    check(rtObjGetTypeName(classPtr).toUIntNative() == nameBuf.toUIntNative(), "rtObjGetTypeName reads name ptr")
    check(rtObjGetTypeArgs(classPtr).toUIntNative() == argsBuf.toUIntNative(), "rtObjGetTypeArgs reads args ptr")
    check(rtObjGetSuperTypeInfo(classPtr).toUIntNative() == superPtr.toUIntNative(), "rtObjGetSuperTypeInfo reads super")
    check(rtObjIsClass(classPtr) && !rtObjIsStruct(classPtr) && !rtObjIsInterface(classPtr), "rtObjIsClass predicate")
    check(rtObjIsFunction(funcPtr) && rtObjIsFunction(closurePtr) && !rtObjIsFunction(classPtr), "rtObjIsFunction direct + closure super")

    // Exercise remaining TypeKind predicates on tiSuper slot
    s.typeKind = TYPE_KIND_INTERFACE; tiSuper.write(0, s)
    check(rtObjIsInterface(superPtr) && !rtObjIsClass(superPtr), "rtObjIsInterface")
    s.typeKind = TYPE_KIND_STRUCT; tiSuper.write(0, s)
    check(rtObjIsStruct(superPtr), "rtObjIsStruct")
    s.typeKind = TYPE_KIND_INT64; tiSuper.write(0, s)
    check(rtObjIsPrimitive(superPtr), "rtObjIsPrimitive")
    s.typeKind = TYPE_KIND_GENERIC_TI; tiSuper.write(0, s)
    check(rtObjIsGeneric(superPtr), "rtObjIsGeneric")
    s.typeKind = TYPE_KIND_ENUM; tiSuper.write(0, s)
    check(rtObjIsEnum(superPtr), "rtObjIsEnum(ENUM)")
    s.typeKind = TYPE_KIND_TEMP_ENUM; tiSuper.write(0, s)
    check(rtObjIsEnum(superPtr), "rtObjIsEnum(TEMP_ENUM)")
    s.typeKind = TYPE_KIND_TUPLE; tiSuper.write(0, s)
    check(rtObjIsTuple(superPtr), "rtObjIsTuple")
    s.typeKind = TYPE_KIND_VARRAY; tiSuper.write(0, s)
    check(rtObjIsReflectUnsupportedType(superPtr) && !rtObjIsReflectUnsupportedType(classPtr), "rtObjIsReflectUnsupportedType")

    // Verify `rtObjIsWrapperClassForAutoEnv`, `rtObjGet{NumOf,}FunctionSignatureTypes`, and `typeInfoIsClassSubTypeEh`.
    let cwName = LibC.malloc<UInt8>(count: 16)
    // "p:$Cw$env\0"
    cwName.write(0, 112u8); cwName.write(1, 58u8); cwName.write(2, 36u8); cwName.write(3, 67u8)
    cwName.write(4, 119u8); cwName.write(5, 36u8); cwName.write(6, 101u8); cwName.write(7, 0u8)
    c.typeInfoName = cwName
    tiClass.write(0, c)
    check(rtObjIsWrapperClassForAutoEnv(classPtr), "rtObjIsWrapperClassForAutoEnv matches :$Cw$")
    c.typeInfoName = nameBuf
    tiClass.write(0, c)
    check(!rtObjIsWrapperClassForAutoEnv(classPtr), "rtObjIsWrapperClassForAutoEnv rejects non-wrapper")
    check(!rtObjIsWrapperClassForAutoEnv(CPointer<Unit>()), "rtObjIsWrapperClassForAutoEnv null -> false")

    // Function signature: `tiFunc.typeArgs[0] = tiSig`, where `tiSig.typeArgsNum = 3`, `tiSig.typeArgs = sigTypes`.
    let tiSig = LibC.malloc<TypeInfoRaw>(count: 1)
    let sigTypes = LibC.malloc<CPointer<TypeInfoRaw>>(count: 3)
    var sigVal = TypeInfoRaw()
    sigVal.typeKind = TYPE_KIND_TUPLE
    sigVal.typeArgsNum = 3u8
    sigVal.typeArgs = sigTypes
    tiSig.write(0, sigVal)
    let fnArgsBuf = LibC.malloc<CPointer<TypeInfoRaw>>(count: 1)
    fnArgsBuf.write(0, tiSig)
    f.typeArgs = fnArgsBuf
    tiFunc.write(0, f)
    check(rtObjGetNumOfFunctionSignatureTypes(funcPtr) == 3u32, "rtObjGetNumOfFunctionSignatureTypes direct FUNC == 3")
    check(rtObjGetNumOfFunctionSignatureTypes(closurePtr) == 3u32, "rtObjGetNumOfFunctionSignatureTypes closure super FUNC == 3")
    check(rtObjGetNumOfFunctionSignatureTypes(classPtr) == 0u32, "rtObjGetNumOfFunctionSignatureTypes non-func == 0")
    check(rtObjGetFunctionSignatureTypes(funcPtr).toUIntNative() == sigTypes.toUIntNative(), "rtObjGetFunctionSignatureTypes direct FUNC")
    check(rtObjGetFunctionSignatureTypes(closurePtr).toUIntNative() == sigTypes.toUIntNative(), "rtObjGetFunctionSignatureTypes closure")
    check(rtObjGetFunctionSignatureTypes(classPtr).isNull(), "rtObjGetFunctionSignatureTypes non-func -> null")

    // Static-GI (`uuid == 0`) exception subtype check via `typeInfoIsClassSubTypeEh`.
    let giTis = LibC.malloc<TypeInfoRaw>(count: 3)
    memset(CPointer<Unit>(giTis), 0, 3 * TI64_TOTAL_SIZE)
    let giBaseA = giTis + 0
    let giBaseB = giTis + 1
    let giSub = giTis + 2
    var g0 = TypeInfoRaw(); g0.typeKind = TYPE_KIND_CLASS; g0.typeInfoName = cwName; giBaseA.write(0, g0)
    var g1 = TypeInfoRaw(); g1.typeKind = TYPE_KIND_CLASS; g1.typeInfoName = cwName; giBaseB.write(0, g1)
    var g2 = TypeInfoRaw(); g2.typeKind = TYPE_KIND_CLASS; g2.typeInfoName = nameBuf; g2.superOrComponent = giBaseA; giSub.write(0, g2)
    check(typeInfoIsClassSubTypeEh(giSub, giBaseB), "typeInfoIsClassSubTypeEh matches static_gi (uuid=0) by super name")
    check(!typeInfoIsClassSubTypeEh(giBaseA, giSub), "typeInfoIsClassSubTypeEh rejects reverse static_gi")

    LibC.free(giTis)
    LibC.free(fnArgsBuf)
    LibC.free(sigTypes)
    LibC.free(tiSig)
    LibC.free(cwName)
    LibC.free(objBuf)
    LibC.free(argsBuf)
    LibC.free(nameBuf)
    LibC.free(tis)
}

main(): Int64 {
    unsafe {
        testAbiLayoutsAndOffsets()
        testStateWordBitfieldsAndAtomics()
        testL14IsSuperReadyAndSubtyping()
        testGCTibSlotStream()
        testCompactFuncMap3()
        testVarIntAndStackMapFindRowAndBitmaps()
        testEhLsdaScanner()
        testPureCangjieAbiRtObjEntrypoints()
    }
    println("rt_obj_test: passed=${g_passedChecks} failed=${g_failedChecks}")
    return if (g_failedChecks == 0 && g_passedChecks > 0) { 0 } else { 1 }
}
