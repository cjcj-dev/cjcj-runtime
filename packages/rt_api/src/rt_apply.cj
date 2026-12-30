// Reflection entry for all Cangjie return and parameter ABIs. Pack actual
// arguments, sret buffers, and trailing type metadata for the platform N2C stub.
package rt_api

import rt_asm.{asmReadSp, asmReadFp}
import rt_eh.{ehEnterApplyBoundary, ehLeaveApplyBoundary, ehArmRethrowC2R}
import rt_mem.{atomicLoadAcquireU64, rawReadU64, rawReadU32, rawReadU8, rawWriteU64, rawMemCopy}
import rt_loader.{
    omMethodIsInitializer, omMethodGetEntryPoint, omMethodGetGenericParameterInfo,
    loaderGetMethodReturnType, loaderGetActualParameterInfo, loaderGetOrCreateTypeInfo,
    MI_OFF_ACTUAL_PARAM_CNT, MI_OFF_MODIFIER, PI_OFF_TYPE, TI_OFF_TYPE_ARGS_NUM, TI_OFF_TYPE_ARGS,
    TI_OFF_SOURCE_GENERIC, TI_OFF_FIELDS,
    TI_OFF_SUPER, TI_OFF_GCTIB, TI_OFF_FLAG, TI_MODIFIER_UNKNOWN_SIZE, TI_OFF_REFLECT,
    EI_OFF_MODIFIER, omTypeIsEnumCtor, miKnownEnumReceiver,
    omTypeGetReflectionVersion, omTypeGetModifier, omTypeIsZeroSizedEnum,
    loaderGetEnumConstructorInfoFromAny, tiIsGenericInstance,
    META_KIND_RAWARRAY, META_KIND_VARRAY, META_KIND_CPOINTER, TT_OFF_REFLECT_INFO
}
import rt_obj.{
    isRefTypeKind, TYPE_KIND_NOTHING, TYPE_KIND_UNIT, TYPE_KIND_BOOL, TYPE_KIND_INT_NATIVE,
    TYPE_KIND_FLOAT16, TYPE_KIND_FLOAT32, TYPE_KIND_FLOAT64, TYPE_KIND_CSTRING, TYPE_KIND_CFUNC,
    TI64_TYPE_OFFSET, TI64_INSTANCE_SIZE_OFFSET,
    TYPE_KIND_ENUM, TYPE_KIND_TEMP_ENUM, TYPE_KIND_STRUCT, TYPE_KIND_TUPLE, TYPE_KIND_VARRAY,
    TYPE_KIND_GENERIC_TI, TYPE_KIND_GENERIC_CUSTOM,
    typeKindIsClass, typeKindIsGeneric, TYPE_FLAG_HAS_REF_FIELD, GCTibSlotStream
}
import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_zgc.zGlobalsIsHeapAddress
import rt_zgc_cycle.{
    zMccNewObject, zMccReadRefField, zMccReadStructField, zMccWriteStructField, zRuntimePinArray,
    zMccCreateExportHandle, zMccRemoveExportedRef, Z_INVALID_EXPORT_HANDLE,
    zRuntimeRegisterRootRange, zRuntimeUnregisterRootRange
}

@FastNative
foreign func ApplyCangjieMethodStub(args: UInt64, stackBytes: UInt64, entry: UInt64, tls: UInt64, sret: UInt64): UInt64

@FastNative
foreign func ApplyCangjieMethodStubFloat32(args: UInt64, stackBytes: UInt64, entry: UInt64, tls: UInt64, sret: UInt64): Float32

@FastNative
foreign func ApplyCangjieMethodStubFloat64(args: UInt64, stackBytes: UInt64, entry: UInt64, tls: UInt64, sret: UInt64): Float64

@FastNative
foreign func CJ_MCC_ThrowException(ex: UInt64): Unit

@When[arch == "aarch64"]
const APPLY_GPRS: UInt64 = 8u64
@When[arch != "aarch64" && os == "Windows"]
const APPLY_GPRS: UInt64 = 4u64
@When[arch != "aarch64" && os != "Windows"]
const APPLY_GPRS: UInt64 = 6u64

@When[os == "Windows"]
const APPLY_FPRS: UInt64 = 4u64
@When[os != "Windows"]
const APPLY_FPRS: UInt64 = 8u64

@When[arch == "aarch64"]
const APPLY_SRET_IN_X8: Bool = true
@When[arch != "aarch64"]
const APPLY_SRET_IN_X8: Bool = false

@When[os == "Windows"]
const APPLY_SHARED_REG_IDX: Bool = true
@When[os != "Windows"]
const APPLY_SHARED_REG_IDX: Bool = false

const APPLY_REG_SLOTS: UInt64 = APPLY_GPRS + APPLY_FPRS
const APPLY_BUF_WORDS: UInt64 = 80u64
const APPLY_INLINE_SRET_BYTES: UInt64 = 512u64

const MODIFIER_MUT: UInt32 = 0x0000_0800u32
const MODIFIER_HAS_SRET0: UInt32 = 0x0002_0000u32
const MODIFIER_HAS_SRET1: UInt32 = 0x0004_0000u32
const MODIFIER_HAS_SRET2: UInt32 = 0x0008_0000u32
const MODIFIER_HAS_SRET3: UInt32 = 0x0010_0000u32
const MODIFIER_SRET_MASK: UInt32 = 0x001E_0000u32

const PI_OFF_IS_GENERIC: UInt64 = 12u64
const MI_OFF_DECLARING_TYPE: UInt64 = 40u64
const GTI_OFF_TYPE: UInt64 = 8u64
const GTI_OFF_ARGS_NUM: UInt64 = 9u64
const GTI_OFF_ARGS_OR_CONSTRAINTS: UInt64 = 16u64
const GTI_OFF_SOURCE_GENERIC: UInt64 = 24u64
const RI_OFF_DECLARING_GTI: UInt64 = 32u64

const APPLY_INVALID = !0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPutGpr(buf: UInt64, state: UInt64, word: UInt64): Bool {
    let gIdx = rawReadU64(state)
    if (gIdx < APPLY_GPRS) {
        rawWriteU64(buf + gIdx * 8u64, word)
        rawWriteU64(state, gIdx + 1u64)
        if (APPLY_SHARED_REG_IDX) {
            rawWriteU64(state + 8u64, rawReadU64(state + 8u64) + 1u64)
        }
        return true
    }
    let sIdx = rawReadU64(state + 16u64)
    if (sIdx >= APPLY_BUF_WORDS - 2u64) { return false }
    rawWriteU64(buf + sIdx * 8u64, word)
    rawWriteU64(state + 16u64, sIdx + 1u64)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPutFpr(buf: UInt64, state: UInt64, bits: UInt64): Bool {
    let fIdx = rawReadU64(state + 8u64)
    if (fIdx < APPLY_REG_SLOTS) {
        rawWriteU64(buf + fIdx * 8u64, bits)
        rawWriteU64(state + 8u64, fIdx + 1u64)
        if (APPLY_SHARED_REG_IDX) {
            rawWriteU64(state, rawReadU64(state) + 1u64)
        }
        return true
    }
    let sIdx = rawReadU64(state + 16u64)
    if (sIdx >= APPLY_BUF_WORDS - 2u64) { return false }
    rawWriteU64(buf + sIdx * 8u64, bits)
    rawWriteU64(state + 16u64, sIdx + 1u64)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyView(view: UInt64, count: UInt64): UInt64 {
    if (view == 0u64 || rawReadU64(view + 16u64) != count) { return 0u64 }
    let arr = zMccReadRefField(view, view)
    if (arr == 0u64) { return 0u64 }
    let start = rawReadU64(view + 8u64)
    let size = rawReadU64(arr + 8u64)
    if (start > size || count > size - start) { return 0u64 }
    return arr + 16u64 + start * 8u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtAllocRootRangeBuf(frame: UInt64, size: UInt64): (UInt64, UInt64) {
    if (size == 0u64 || size > 0xffff_ff00u64) { return (0u64, 0u64) }
    // [0..32): block header {next, bytes, pinCount=0, pinList=0}
    // [32..64): off-heap intrusive ZRS_ROOT_RANGES node {prev, next, low, high}
    // [64..64+size): sret buffer
    let bytes = (64u64 + size + 7u64) & !7u64
    let block = vmemCommitAnon(bytes)
    if (block == 0u64) { return (0u64, 0u64) }
    rawWriteU64(block, rawReadU64(frame))
    rawWriteU64(frame, block)
    rawWriteU64(block + 8u64, bytes)
    rawWriteU64(block + 16u64, 0u64)
    rawWriteU64(block + 24u64, 0u64)
    return (block + 32u64, block + 64u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtAllocNativeBuf(frame: UInt64, size: UInt64): UInt64 {
    if (size == 0u64) { return 0u64 }
    if (size > 0xffff_ff00u64) { return 0u64 }
    let bytes = (32u64 + size + 7u64) & !7u64
    let block = vmemCommitAnon(bytes)
    if (block == 0u64) { return 0u64 }
    rawWriteU64(block, rawReadU64(frame))
    rawWriteU64(frame, block)
    rawWriteU64(block + 8u64, bytes)
    rawWriteU64(block + 16u64, 0u64)
    rawWriteU64(block + 24u64, 0u64)
    return block + 32u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCopyValueToBox(box: UInt64, ti: UInt64, src: UInt64, size: UInt64): Unit {
    if (box == 0u64 || src == 0u64 || size == 0u64) { return }
    let hasRefs = (rawReadU8(ti + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) != 0u8
    if (hasRefs) {
        let _ = zMccWriteStructField(box, box + 8u64, size, src, size, rawReadU64(ti + TI_OFF_GCTIB))
    } else {
        rawMemCopy(box + 8u64, src, size)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtResolveGenericType(method: UInt64, gti: UInt64, types: UInt64, gcnt: UInt64, depth: UInt32): UInt64 {
    if (gti == 0u64 || depth > 16u32) { return 0u64 }
    let kind = Int8(rawReadU8(gti + GTI_OFF_TYPE))
    if (kind == TYPE_KIND_GENERIC_TI) {
        if (types != 0u64 && gcnt != 0u64) {
            var idx = 0u64
            while (idx < gcnt) {
                if (omMethodGetGenericParameterInfo(method, UInt32(idx)) == gti) {
                    return rawReadU64(types + idx * 8u64)
                }
                idx += 1u64
            }
        }
        let declTi = rawReadU64(method + MI_OFF_DECLARING_TYPE)
        if (declTi == 0u64 || !tiIsGenericInstance(declTi)) { return 0u64 }
        var ri = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(declTi + TI_OFF_REFLECT)) })
        if (ri == 0u64) {
            let src = rawReadU64(declTi + TI_OFF_SOURCE_GENERIC)
            if (src != 0u64) { ri = rawReadU64(src + TT_OFF_REFLECT_INFO) }
        }
        let declGti = if (ri != 0u64) { rawReadU64(ri + RI_OFF_DECLARING_GTI) } else { 0u64 }
        if (declGti == 0u64) { return 0u64 }
        let dCnt = UInt64(rawReadU8(declGti + GTI_OFF_ARGS_NUM))
        let dArr = rawReadU64(declGti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        var tArgs = rawReadU64(declTi + TI_OFF_TYPE_ARGS)
        var tLimit = dCnt
        let dKind = Int8(rawReadU8(declTi + UInt64(TI64_TYPE_OFFSET)))
        if (tArgs == 0u64 && (dKind == META_KIND_RAWARRAY || dKind == META_KIND_CPOINTER || dKind == META_KIND_VARRAY)) {
            tArgs = declTi + TI_OFF_SUPER
            tLimit = if (dCnt > 1u64) { 1u64 } else { dCnt }
        }
        var idx = 0u64
        while (idx < tLimit && dArr != 0u64 && tArgs != 0u64) {
            if (rawReadU64(dArr + idx * 8u64) == gti) {
                return rawReadU64(tArgs + idx * 8u64)
            }
            idx += 1u64
        }
        return 0u64
    }
    if (kind == TYPE_KIND_GENERIC_CUSTOM) {
        let tt = rawReadU64(gti + GTI_OFF_SOURCE_GENERIC)
        let cnt = UInt64(rawReadU8(gti + GTI_OFF_ARGS_NUM))
        let gArr = rawReadU64(gti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        if (tt == 0u64 || cnt == 0u64 || cnt > 256u64 || gArr == 0u64) { return 0u64 }
        var resolved = VArray<UInt64, $256>(repeat: 0u64)
        let resolvedPtr = UInt64(unsafe { CPointer<UInt64>(inout resolved).toUIntNative() })
        var idx = 0u64
        while (idx < cnt) {
            let sub = rawReadU64(gArr + idx * 8u64)
            var rTi = sub
            if (sub != 0u64 && typeKindIsGeneric(Int8(rawReadU8(sub + UInt64(TI64_TYPE_OFFSET))))) {
                rTi = rtResolveGenericType(method, sub, types, gcnt, depth + 1u32)
                if (rTi == 0u64 || typeKindIsGeneric(Int8(rawReadU8(rTi + UInt64(TI64_TYPE_OFFSET))))) {
                    return 0u64
                }
            }
            rawWriteU64(resolvedPtr + idx * 8u64, rTi)
            idx += 1u64
        }
        return loaderGetOrCreateTypeInfo(tt, UInt32(cnt), resolvedPtr)
    }
    return gti
}

// The carrier scans the frame, including the managed receiver base. Native
// value copies live outside that scan, so root and pin each managed slot.
// A block stores next, mapping size, pin count, and the pin list address,
// followed by the zero-filled ABI value and (object, handle) pairs.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSnapshot(frame: UInt64, obj: UInt64, ti: UInt64, layout: UInt64): UInt64 {
    let size = UInt64(rawReadU32(layout + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    let width = UInt64(rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    let capacity = if (size > width) { size } else { width }
    if (capacity == 0u64) { return 0u64 }
    let refs = (rawReadU8(layout + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) != 0u8
    let bitmap = if (refs) { rawReadU64(layout + TI_OFF_GCTIB) } else { 0u64 }
    let offset = (32u64 + capacity + 7u64) & !7u64
    let bytes = offset + (if (refs) { (size >> 3) * 16u64 } else { 0u64 })
    let block = vmemCommitAnon(bytes)
    if (block == 0u64) { return APPLY_INVALID }
    rawWriteU64(block, rawReadU64(frame))
    rawWriteU64(frame, block)
    rawWriteU64(block + 8u64, bytes)
    rawWriteU64(block + 24u64, block + offset)
    let dst = block + 32u64
    // A constructor box can be shorter than its parent enum. Only the
    // active layout describes readable bytes and reference positions.
    let _ = zMccReadStructField(dst, obj, obj + 8u64, size, bitmap)
    if (refs) {
        var slots = unsafe { GCTibSlotStream.fromNativeGCTib(bitmap, UIntNative(dst)) }
        var slot = UInt64(unsafe { slots.nextSlotAddr() })
        while (slot != 0u64) {
            if (slot < dst || slot + 8u64 > dst + size) { return APPLY_INVALID }
            let ref = rawReadU64(slot)
            if (ref != 0u64 && zGlobalsIsHeapAddress(ref)) {
                let handle = zMccCreateExportHandle(ref)
                if (handle == Z_INVALID_EXPORT_HANDLE) { return APPLY_INVALID }
                zRuntimePinArray(ref, true)
                let n = rawReadU64(block + 16u64)
                let pair = block + offset + n * 16u64
                rawWriteU64(pair, ref)
                rawWriteU64(pair + 8u64, handle)
                rawWriteU64(block + 16u64, n + 1u64)
            }
            slot = UInt64(unsafe { slots.nextSlotAddr() })
        }
    }
    return dst
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnumWord(frame: UInt64, obj: UInt64, ti: UInt64, receiver: Bool): UInt64 {
    let sup = rawReadU64(ti + TI_OFF_SUPER)
    let parent = if (omTypeIsEnumCtor(ti) != 0u32 && sup != 0u64) { sup } else { ti }
    if (parent == 0u64) { return APPLY_INVALID }
    let directInfo = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(parent + TI_OFF_REFLECT)) })
    let isTempEnum = Int8(rawReadU8(parent + UInt64(TI64_TYPE_OFFSET))) == TYPE_KIND_TEMP_ENUM
    var info = directInfo
    if (info == 0u64) {
        let src = rawReadU64(parent + TI_OFF_SOURCE_GENERIC)
        if (src != 0u64) { info = rawReadU64(src + TT_OFF_REFLECT_INFO) }
    }
    if (!isTempEnum && info == 0u64) { return APPLY_INVALID }
    let flags = if (isTempEnum) { 0x4000u32 } else { rawReadU32(info + EI_OFF_MODIFIER) }
    if (!isTempEnum && omTypeIsZeroSizedEnum(ti) != 0u32) { return 0u64 }
    if ((flags & 0x2000u32) != 0u32) {
        if (rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)) == 0u32) { return 0u64 }
        return UInt64(rawReadU32(obj + 8u64))
    }
    if ((flags & 0x8000u32) != 0u32) {
        let fields = rawReadU64(ti + TI_OFF_FIELDS)
        if (fields != 0u64) {
            let first = rawReadU64(fields)
            if (first != 0u64 && Int8(rawReadU8(first + UInt64(TI64_TYPE_OFFSET))) != TYPE_KIND_BOOL) {
                return zMccReadRefField(obj, obj + 8u64)
            }
        }
    }
    if (receiver && (flags & 0x4000u32) != 0u32) { return obj }
    let ctor = loaderGetEnumConstructorInfoFromAny(obj)
    if (ctor != 0u64) {
        let layout = rawReadU64(ctor + 8u64)
        if (layout == 0u64) { return APPLY_INVALID }
        return rtSnapshot(frame, obj, ti, layout)
    }
    // Frontend-specialized generic enums (e.g. Option<String>) may leave
    // TI_OFF_REFLECT unset while carrying exact instanceSize and GCTIB on ti.
    if (directInfo == 0u64) {
        return rtSnapshot(frame, obj, ti, ti)
    }
    return APPLY_INVALID
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStructReceiver(frame: UInt64, obj: UInt64, ti: UInt64): UInt64 {
    let size = UInt64(rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    if (size == 0u64) { return 0u64 }
    if ((rawReadU8(ti + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) == 0u8) {
        return rtSnapshot(frame, obj, ti, ti)
    }
    // A mut method can install new references. Keep this copy in a typed
    // object so the collector sees those writes throughout the call.
    if (size > 0xffff_fff7u64) { return APPLY_INVALID }
    let heap = zGlobalsIsHeapAddress(obj)
    if (heap) { zRuntimePinArray(obj, true) }
    let copy = zMccNewObject(ti, UInt32(size + 8u64))
    if (copy != 0u64) {
        rawWriteU64(frame + 8u64, copy)
        zRuntimePinArray(copy, true)
        let _ = zMccWriteStructField(copy, copy + 8u64, size, obj + 8u64, size, rawReadU64(ti + TI_OFF_GCTIB))
    }
    if (heap) { zRuntimePinArray(obj, false) }
    return if (copy == 0u64) { APPLY_INVALID } else { copy + 8u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApply(method: UInt64, receiver: UInt64, generic: UInt64, actual: UInt64, thisTi: UInt64, isStatic: Bool): UInt64 {
    // frame[0]: native snapshot/buffer block list
    // frame[1]: pinned receiver / mutable struct copy / ctor object
    // frame[2]: sret slot (SRET1: ObjRef*; SRET3: ObjRef; SRET0/2/enum: pre-allocated box)
    // frame[3]: pinned sret object (always unpinned even if callee overwrites frame[2])
    // frame[4]: pointer to off-heap intrusive ZGC root-range node (never stack-allocated,
    //           so an exception unwinding past rtApply never leaves a dangling stack node)
    // frame[5]: escaping exception ref captured at ApplyCangjieMethodStub EH boundary
    var roots = VArray<UInt64, $6>(repeat: 0u64)
    let frame = UInt64(unsafe { CPointer<UInt64>(inout roots).toUIntNative() })
    let result = rtApplyImpl(method, receiver, generic, actual, thisTi, isStatic, frame)
    let rootNode = rawReadU64(frame + 32u64)
    if (rootNode != 0u64) {
        zRuntimeUnregisterRootRange(rootNode)
    }
    var block = rawReadU64(frame)
    while (block != 0u64) {
        var n = rawReadU64(block + 16u64)
        while (n != 0u64) {
            n -= 1u64
            let pair = rawReadU64(block + 24u64) + n * 16u64
            zRuntimePinArray(rawReadU64(pair), false)
            let _ = zMccRemoveExportedRef(rawReadU64(pair + 8u64))
        }
        let next = rawReadU64(block)
        let _ = vmemRelease(block, rawReadU64(block + 8u64))
        block = next
    }
    let copy = rawReadU64(frame + 8u64)
    if (copy != 0u64) { zRuntimePinArray(copy, false) }
    let sretPin = rawReadU64(frame + 24u64)
    if (sretPin != 0u64) { zRuntimePinArray(sretPin, false) }
    let escapedEx = rawReadU64(frame + 40u64)
    if (escapedEx != 0u64) {
        let tls = unsafe { rtCarrierTls() }
        if (tls != 0u64) { rawWriteU64(tls + CARRIER_GROW_REQUEST, 0u64) }
        ehArmRethrowC2R()
        unsafe { CJ_MCC_ThrowException(escapedEx) }
    }
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyImpl(method: UInt64, receiver: UInt64, generic: UInt64, actual: UInt64,
    thisTi: UInt64, isStatic: Bool, frame: UInt64): UInt64 {
    if (method == 0u64 || (!isStatic && receiver == 0u64)) { return 0u64 }
    let entry = omMethodGetEntryPoint(method)
    let rawRetTi = loaderGetMethodReturnType(method)
    if (entry == 0u64 || rawRetTi == 0u64) { return 0u64 }

    let counts = UInt64(rawReadU32(method + MI_OFF_ACTUAL_PARAM_CNT))
    let argc = counts & 0xffffu64
    let gcnt = counts >> 16u64

    var resultTi = rawRetTi
    var kind = Int8(rawReadU8(resultTi + UInt64(TI64_TYPE_OFFSET)))
    if (typeKindIsGeneric(kind)) {
        if (gcnt == 0u64) { return 0u64 }
        let preTypes = rtApplyView(generic, gcnt)
        if (preTypes == 0u64) { return 0u64 }
        resultTi = rtResolveGenericType(method, resultTi, preTypes, gcnt, 0u32)
        if (resultTi == 0u64) { return 0u64 }
        kind = Int8(rawReadU8(resultTi + UInt64(TI64_TYPE_OFFSET)))
        if (typeKindIsGeneric(kind)) { return 0u64 }
    }

    let modifier = rawReadU32(method + MI_OFF_MODIFIER)
    let sret0 = (modifier & MODIFIER_HAS_SRET0) != 0u32
    let sret1 = (modifier & MODIFIER_HAS_SRET1) != 0u32
    let sret2 = (modifier & MODIFIER_HAS_SRET2) != 0u32
    let sret3 = (modifier & MODIFIER_HAS_SRET3) != 0u32
    let hasSret = (modifier & MODIFIER_SRET_MASK) != 0u32

    let ti = rawReadU64(method + MI_OFF_DECLARING_TYPE)
    let isInit = isStatic && ti != 0u64 && omMethodIsInitializer(method)
    let declKind = if (ti != 0u64) { Int8(rawReadU8(ti + UInt64(TI64_TYPE_OFFSET))) } else { 0i8 }
    let isClassCtor = isInit && typeKindIsClass(declKind)
    let isStructCtor = isInit && declKind == TYPE_KIND_STRUCT
    let unknownStructCtor = if (isStructCtor) {
        if (omTypeGetReflectionVersion(ti) == 0u32) {
            rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM) != 0u8
        } else { (omTypeGetModifier(ti) & TI_MODIFIER_UNKNOWN_SIZE) != 0u32 }
    } else { false }

    var words = VArray<UInt64, $80>(repeat: 0u64)
    let args = UInt64(unsafe { CPointer<UInt64>(inout words).toUIntNative() })
    var stateArr = VArray<UInt64, $3>(repeat: 0u64)
    stateArr[0] = 0u64
    stateArr[1] = APPLY_GPRS
    stateArr[2] = APPLY_REG_SLOTS
    let state = UInt64(unsafe { CPointer<UInt64>(inout stateArr).toUIntNative() })

    var sretInline = VArray<UInt64, $64>(repeat: 0u64)
    let sretInlinePtr = UInt64(unsafe { CPointer<UInt64>(inout sretInline).toUIntNative() })
    let retSize = UInt64(rawReadU32(resultTi + UInt64(TI64_INSTANCE_SIZE_OFFSET)))

    var sretArg = sretInlinePtr
    var sretBuf = 0u64

    // Prepare sret storage & pre-allocate managed result boxes BEFORE reading
    // actual/generic RawArray slices, so no GC occurs after staging raw views.
    if (sret1) {
        if (!isRefTypeKind(kind)) {
            if (retSize > 0xffff_fff7u64) { return 0u64 }
            let obj = zMccNewObject(resultTi, UInt32(retSize + 8u64))
            if (obj == 0u64) { return 0u64 }
            rawWriteU64(frame + 16u64, obj)
            rawWriteU64(frame + 24u64, obj)
            zRuntimePinArray(obj, true)
        }
        sretArg = frame + 16u64
        if (!APPLY_SRET_IN_X8) {
            if (!rtPutGpr(args, state, sretArg)) { return 0u64 }
        }
    } else if (sret3) {
        if (retSize > 0xffff_fff7u64) { return 0u64 }
        let obj = zMccNewObject(resultTi, UInt32(retSize + 8u64))
        if (obj == 0u64) { return 0u64 }
        rawWriteU64(frame + 16u64, obj)
        rawWriteU64(frame + 24u64, obj)
        zRuntimePinArray(obj, true)
        sretArg = obj
        if (!APPLY_SRET_IN_X8) {
            if (!rtPutGpr(args, state, obj)) { return 0u64 }
        }
    } else if (sret0 || sret2) {
        if (!isRefTypeKind(kind) && !(isClassCtor && kind == TYPE_KIND_UNIT)) {
            if (retSize > 0xffff_fff7u64) { return 0u64 }
            let box = zMccNewObject(resultTi, UInt32(retSize + 8u64))
            if (box == 0u64) { return 0u64 }
            rawWriteU64(frame + 16u64, box)
            rawWriteU64(frame + 24u64, box)
            zRuntimePinArray(box, true)
        }
        if (retSize <= APPLY_INLINE_SRET_BYTES) {
            sretBuf = sretInlinePtr
        } else if ((rawReadU8(resultTi + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) != 0u8) {
            let (rootNode, buf) = rtAllocRootRangeBuf(frame, retSize)
            if (buf == 0u64) { return 0u64 }
            sretBuf = buf
            rawWriteU64(frame + 32u64, rootNode)
            zRuntimeRegisterRootRange(rootNode, sretBuf, sretBuf + ((retSize + 7u64) & !7u64))
        } else {
            sretBuf = rtAllocNativeBuf(frame, retSize)
            if (sretBuf == 0u64) { return 0u64 }
        }
        sretArg = sretBuf
        if (!APPLY_SRET_IN_X8) {
            if (!rtPutGpr(args, state, sretBuf)) { return 0u64 }
        }
    } else if (!isRefTypeKind(kind) && kind == TYPE_KIND_ENUM) {
        // Non-sret enum return (e.g. OptionLikeRefEnum / enumkind0): pre-allocate
        // box so ref-bearing returns (Option<Object>) are copied without GC window.
        if (retSize > 0xffff_fff7u64) { return 0u64 }
        let box = zMccNewObject(resultTi, UInt32(retSize + 8u64))
        if (box == 0u64) { return 0u64 }
        rawWriteU64(frame + 16u64, box)
        rawWriteU64(frame + 24u64, box)
        zRuntimePinArray(box, true)
    }

    var structCtorBuf = 0u64
    var structCtorSize = 0u64
    var structCtorDirect = false
    if (isClassCtor || (isStructCtor && unknownStructCtor)) {
        let size = rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET))
        if (size > 0xffff_fff7u32) { return 0u64 }
        let obj = zMccNewObject(ti, size + 8u32)
        if (obj == 0u64) { return 0u64 }
        rawWriteU64(frame + 8u64, obj)
        zRuntimePinArray(obj, true)
        if (!rtPutGpr(args, state, obj)) { return 0u64 }
    } else if (isStructCtor) {
        structCtorSize = UInt64(rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
        if (structCtorSize > 0xffff_fff7u64) { return 0u64 }
        let box = zMccNewObject(ti, UInt32(structCtorSize + 8u64))
        if (box == 0u64) { return 0u64 }
        rawWriteU64(frame + 8u64, box)
        zRuntimePinArray(box, true)
        var structCtorBp = 0u64
        if (structCtorSize == 0u64) {
            structCtorBuf = 0u64
        } else if ((rawReadU8(ti + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) != 0u8) {
            // Construct ref-bearing structs directly inside the pinned managed box
            // so ZGC scans and updates references installed mid-constructor.
            structCtorBuf = box + 8u64
            structCtorBp = box
            structCtorDirect = true
        } else if (!hasSret && structCtorSize <= APPLY_INLINE_SRET_BYTES) {
            structCtorBuf = sretInlinePtr
        } else {
            structCtorBuf = rtAllocNativeBuf(frame, structCtorSize)
            if (structCtorBuf == 0u64) { return 0u64 }
        }
        if (!rtPutGpr(args, state, structCtorBuf)) { return 0u64 }
        if (!rtPutGpr(args, state, structCtorBp)) { return 0u64 } // $BP
    } else if (!isStatic) {
        if (ti == 0u64) { return 0u64 }
        var word = receiver
        var base = false
        if (declKind == TYPE_KIND_STRUCT || declKind == TYPE_KIND_ENUM || declKind == TYPE_KIND_TEMP_ENUM) {
            let unknown = if (omTypeGetReflectionVersion(ti) == 0u32) {
                rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM) != 0u8
            } else { (omTypeGetModifier(ti) & TI_MODIFIER_UNKNOWN_SIZE) != 0u32 }
            if (!unknown && declKind == TYPE_KIND_STRUCT) {
                word = rtStructReceiver(frame, receiver, ti)
                base = (modifier & MODIFIER_MUT) != 0u32
            } else if (!unknown && miKnownEnumReceiver(ti, 0u32) != 0u32) {
                word = rtEnumWord(frame, receiver, ti, true)
            }
        }
        if (word == APPLY_INVALID) { return 0u64 }
        if (!rtPutGpr(args, state, word)) { return 0u64 }
        if (base) {
            if (!rtPutGpr(args, state, 0u64)) { return 0u64 }
        }
    }

    let data = rtApplyView(actual, argc)
    let types = rtApplyView(generic, gcnt)
    if ((data == 0u64 && argc != 0u64) || (types == 0u64 && gcnt != 0u64)) { return 0u64 }

    var i = 0u64
    while (i < argc) {
        let param = loaderGetActualParameterInfo(method, UInt32(i))
        if (param == 0u64) { return 0u64 }
        let pTi = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(param + PI_OFF_TYPE)) })
        if (pTi == 0u64) { return 0u64 }
        let k = Int8(rawReadU8(pTi + UInt64(TI64_TYPE_OFFSET)))
        let obj = zMccReadRefField(0u64, data + i * 8u64)
        let isGenParam = typeKindIsGeneric(k) || rawReadU32(param + PI_OFF_IS_GENERIC) != 0u32
        if (isGenParam || isRefTypeKind(k)) {
            if (!rtPutGpr(args, state, obj)) { return 0u64 }
        } else if (k == TYPE_KIND_NOTHING || k == TYPE_KIND_UNIT) {
            if (!rtPutGpr(args, state, 0u64)) { return 0u64 }
        } else if (k == TYPE_KIND_FLOAT16) {
            if (obj == 0u64) { return 0u64 }
            if (!rtPutFpr(args, state, UInt64(rawReadU32(obj + 8u64) & 0xffffu32))) { return 0u64 }
        } else if (k == TYPE_KIND_FLOAT32) {
            if (obj == 0u64) { return 0u64 }
            if (!rtPutFpr(args, state, UInt64(rawReadU32(obj + 8u64)))) { return 0u64 }
        } else if (k == TYPE_KIND_FLOAT64) {
            if (obj == 0u64) { return 0u64 }
            if (!rtPutFpr(args, state, rawReadU64(obj + 8u64))) { return 0u64 }
        } else if (k == TYPE_KIND_ENUM || k == TYPE_KIND_STRUCT || k == TYPE_KIND_TUPLE || k == TYPE_KIND_VARRAY) {
            if (obj == 0u64) { return 0u64 }
            let word = if (k == TYPE_KIND_ENUM) { rtEnumWord(frame, obj, pTi, false) } else {
                rtSnapshot(frame, obj, pTi, pTi)
            }
            if (word == APPLY_INVALID) { return 0u64 }
            if (!rtPutGpr(args, state, word)) { return 0u64 }
        } else if ((k >= TYPE_KIND_BOOL && k <= TYPE_KIND_INT_NATIVE) ||
                   (k >= TYPE_KIND_CSTRING && k <= TYPE_KIND_CFUNC)) {
            if (obj == 0u64) { return 0u64 }
            if (!rtPutGpr(args, state, rawReadU64(obj + 8u64))) { return 0u64 }
        } else {
            return 0u64
        }
        i += 1u64
    }

    i = 0u64
    while (i < gcnt) {
        let concrete = rawReadU64(types + i * 8u64)
        if (concrete == 0u64 || typeKindIsGeneric(Int8(rawReadU8(concrete + UInt64(TI64_TYPE_OFFSET))))) {
            return 0u64
        }
        if (!rtPutGpr(args, state, concrete)) { return 0u64 }
        i += 1u64
    }

    if (!rtPutGpr(args, state, ti)) { return 0u64 } // declaring TypeInfo
    if (isStatic && !isInit) {
        if (!rtPutGpr(args, state, thisTi)) { return 0u64 }
    }

    var sIdx = rawReadU64(state + 16u64)
    if ((sIdx & 1u64) != 0u64) {
        rawWriteU64(args + sIdx * 8u64, 0u64)
        sIdx += 1u64
    }
    let spill = (sIdx - APPLY_REG_SLOTS) * 8u64

    let tls = unsafe { rtCarrierTls() }
    let low = asmReadSp() - spill - 512u64
    if (low < rawReadU64(tls + 40u64)) {
        if (rawReadU64(tls + CARRIER_GROW_REQUEST) == ENTRY_ARMED) {
            rawWriteU64(tls + CARRIER_GROW_REQUEST, low)
        }
        return 0u64
    }

    var result = 0u64
    let prevApply = ehEnterApplyBoundary(asmReadFp())
    if (!hasSret && (kind == TYPE_KIND_FLOAT16 || kind == TYPE_KIND_FLOAT32)) {
        var f32 = VArray<Float32, $1>(repeat: 0.0f32)
        f32[0] = unsafe { ApplyCangjieMethodStubFloat32(args, spill, entry, tls, sretArg) }
        result = UInt64(rawReadU32(UInt64(unsafe { CPointer<Float32>(inout f32).toUIntNative() })))
    } else if (!hasSret && kind == TYPE_KIND_FLOAT64) {
        var f64 = VArray<Float64, $1>(repeat: 0.0)
        f64[0] = unsafe { ApplyCangjieMethodStubFloat64(args, spill, entry, tls, sretArg) }
        result = rawReadU64(UInt64(unsafe { CPointer<Float64>(inout f64).toUIntNative() }))
    } else {
        result = unsafe { ApplyCangjieMethodStub(args, spill, entry, tls, sretArg) }
    }
    let escapedEx = ehLeaveApplyBoundary(prevApply)
    if (escapedEx != 0u64) {
        rawWriteU64(frame + 40u64, escapedEx)
        return 0u64
    }

    if (sret1) {
        return rawReadU64(frame + 16u64)
    }
    if (sret3) {
        if (APPLY_SRET_IN_X8) { return rawReadU64(frame + 16u64) }
        return if (result != 0u64) { result } else { rawReadU64(frame + 16u64) }
    }
    if (isClassCtor) {
        if (kind == TYPE_KIND_UNIT) { return rawReadU64(frame + 8u64) }
        return result
    }
    if (isStructCtor) {
        let box = rawReadU64(frame + 8u64)
        if (!unknownStructCtor && !structCtorDirect && structCtorSize > 0u64) {
            rtCopyValueToBox(box, ti, structCtorBuf, structCtorSize)
        }
        return box
    }
    if (sret0 || sret2) {
        if (isRefTypeKind(kind)) { return result }
        let box = rawReadU64(frame + 16u64)
        if (box != 0u64 && kind != TYPE_KIND_UNIT && retSize > 0u64) {
            rtCopyValueToBox(box, resultTi, sretBuf, retSize)
        }
        return box
    }
    if (isRefTypeKind(kind)) {
        return result
    }
    if (kind == TYPE_KIND_ENUM) {
        let box = rawReadU64(frame + 16u64)
        if (box != 0u64 && retSize > 0u64) {
            var retWord = VArray<UInt64, $1>(repeat: result)
            let retPtr = UInt64(unsafe { CPointer<UInt64>(inout retWord).toUIntNative() })
            rtCopyValueToBox(box, resultTi, retPtr, retSize)
        }
        return box
    }
    if (kind == TYPE_KIND_STRUCT || kind == TYPE_KIND_TUPLE || kind == TYPE_KIND_VARRAY) {
        let box = zMccNewObject(resultTi, UInt32(retSize + 8u64))
        if (box != 0u64 && retSize > 0u64 && result != 0u64) {
            rtCopyValueToBox(box, resultTi, result, retSize)
        }
        return box
    }
    // Primitive value types (Unit, Nothing, Bool, Rune, Int*, UInt*, Float*, CString, CPointer, CFunc).
    let box = zMccNewObject(resultTi, UInt32(retSize + 8u64))
    if (box != 0u64 && kind != TYPE_KIND_UNIT && kind != TYPE_KIND_NOTHING && retSize > 0u64) {
        var retWord = VArray<UInt64, $1>(repeat: result)
        let retPtr = UInt64(unsafe { CPointer<UInt64>(inout retWord).toUIntNative() })
        rawMemCopy(box + 8u64, retPtr, if (retSize <= 8u64) { retSize } else { 8u64 })
    }
    return box
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyInstance(mi: UInt64, obj: UInt64, args: UInt64): UInt64 {
    return rtApply(mi, obj, 0u64, args, 0u64, false)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyStatic(mi: UInt64, args: UInt64, ti: UInt64): UInt64 {
    return rtApply(mi, 0u64, 0u64, args, ti, true)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyGenericInstance(mi: UInt64, obj: UInt64, types: UInt64, args: UInt64): UInt64 {
    return rtApply(mi, obj, types, args, 0u64, false)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyGenericStatic(mi: UInt64, types: UInt64, args: UInt64, ti: UInt64): UInt64 {
    return rtApply(mi, 0u64, types, args, ti, true)
}
