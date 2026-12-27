// Reflection entry for reference and integer signatures. Pack the actual
// arguments and trailing type metadata for the platform's N2C call stub.
package rt_api

import rt_asm.{asmReadSp}
import rt_mem.{rawReadU64, rawReadU32, rawReadU8, rawWriteU64}
import rt_loader.{omMethodGetEntryPoint, omMethodHasSRet, loaderGetMethodReturnType,
    loaderGetActualParameterInfo, MI_OFF_ACTUAL_PARAM_CNT, PI_OFF_TYPE}
import rt_obj.{isRefTypeKind, TYPE_KIND_UNIT, TYPE_KIND_INT_NATIVE, TI64_TYPE_OFFSET, TI64_INSTANCE_SIZE_OFFSET}
import rt_zgc_cycle.{zMccNewObject, zMccReadRefField}

@FastNative
foreign func ApplyCangjieMethodStub(args: UInt64, stackBytes: UInt64, entry: UInt64, tls: UInt64, sret: UInt64): UInt64

@When[arch == "aarch64"]
const APPLY_GPRS: UInt64 = 8u64
@When[arch != "aarch64"]
const APPLY_GPRS: UInt64 = 6u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPutArgument(buf: UInt64, index: UInt64, word: UInt64): Unit {
    // The eight FP register slots precede spill arguments.
    let slot = if (index < APPLY_GPRS) { index } else { index + 8u64 }
    rawWriteU64(buf + slot * 8u64, word)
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
func rtApply(method: UInt64, receiver: UInt64, generic: UInt64, actual: UInt64, thisTi: UInt64, isStatic: Bool): UInt64 {
    if (method == 0u64 || (!isStatic && receiver == 0u64)) { return 0u64 }
    let entry = omMethodGetEntryPoint(method)
    let resultTi = loaderGetMethodReturnType(method)
    if (entry == 0u64 || resultTi == 0u64) { return 0u64 }
    let kind = Int8(rawReadU8(resultTi + UInt64(TI64_TYPE_OFFSET)))
    // Do not call a target with a guessed value-record or floating-point ABI.
    if (!isRefTypeKind(kind) && (kind < TYPE_KIND_UNIT || kind > TYPE_KIND_INT_NATIVE)) { return 0u64 }
    if (omMethodHasSRet(method) != 0u32 && kind != TYPE_KIND_UNIT) { return 0u64 }
    let counts = UInt64(rawReadU32(method + MI_OFF_ACTUAL_PARAM_CNT))
    let argc = counts & 0xffffu64
    let gcnt = counts >> 16u64
    var words = VArray<UInt64, $64>(repeat: 0u64)
    if (argc + gcnt > 52u64) { return 0u64 }
    let args = UInt64(unsafe { CPointer<UInt64>(inout words).toUIntNative() })
    let tls = unsafe { rtCarrierTls() }
    var n = 0u64
    let out = args + 63u64 * 8u64
    if (APPLY_GPRS == 6u64 && kind == TYPE_KIND_UNIT) {
        rtPutArgument(args, n, out)
        n += 1u64
    }
    if (!isStatic) {
        rtPutArgument(args, n, receiver)
        n += 1u64
    }
    let data = rtApplyView(actual, argc)
    let types = rtApplyView(generic, gcnt)
    if ((data == 0u64 && argc != 0u64) || (types == 0u64 && gcnt != 0u64)) { return 0u64 }
    var i = 0u64
    while (i < argc) {
        let param = loaderGetActualParameterInfo(method, UInt32(i))
        if (param == 0u64) { return 0u64 }
        let ti = rawReadU64(param + PI_OFF_TYPE)
        if (ti == 0u64) { return 0u64 }
        let k = Int8(rawReadU8(ti + UInt64(TI64_TYPE_OFFSET)))
        let obj = zMccReadRefField(0u64, data + i * 8u64)
        if (isRefTypeKind(k)) {
            rtPutArgument(args, n, obj)
        } else if (k > TYPE_KIND_UNIT && k <= TYPE_KIND_INT_NATIVE && obj != 0u64) {
            rtPutArgument(args, n, rawReadU64(obj + 8u64))
        } else {
            return 0u64
        }
        i += 1u64
        n += 1u64
    }
    i = 0u64
    while (i < gcnt) {
        rtPutArgument(args, n, rawReadU64(types + i * 8u64))
        n += 1u64
        i += 1u64
    }
    rtPutArgument(args, n, rawReadU64(method + 40u64)) // declaring TypeInfo
    n += 1u64
    if (isStatic) {
        rtPutArgument(args, n, thisTi)
        n += 1u64
    }
    let spill = if (n > APPLY_GPRS) { ((n - APPLY_GPRS + 1u64) & !1u64) * 8u64 } else { 0u64 }
    let low = asmReadSp() - spill - 512u64
    if (low < rawReadU64(tls + 40u64)) {
        if (rawReadU64(tls + CARRIER_GROW_REQUEST) == ENTRY_ARMED) {
            rawWriteU64(tls + CARRIER_GROW_REQUEST, low)
        }
        return 0u64
    }
    let result = unsafe { ApplyCangjieMethodStub(args, spill, entry, tls, out) }
    if (isRefTypeKind(kind)) { return result }
    let box = zMccNewObject(resultTi, rawReadU32(resultTi + UInt64(TI64_INSTANCE_SIZE_OFFSET)) + 8u32)
    if (box != 0u64 && kind != TYPE_KIND_UNIT) { rawWriteU64(box + 8u64, result) }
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
