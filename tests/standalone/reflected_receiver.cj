// Probe exactly what the reflected call stub passes in the receiver slot.
// The inactive bytes of the large case are deliberately nonzero in the source.
@FastNative
foreign func CJ_MCC_ApplyCJInstanceMethod(method: UInt64, receiver: UInt64, args: UInt64): UInt64

@FastNative
foreign func CJ_MCC_ApplyCJGenericInstanceMethod(method: UInt64, receiver: UInt64, types: UInt64, args: UInt64): UInt64

@FastNative
foreign func CJ_MCC_CreateExportHandle(obj: UInt64): UInt64
@FastNative
foreign func CJ_MCC_RemoveExportedRef(handle: UInt64): UInt64

@C
func inspectRecord(value: UInt64, declaring: UInt64): UInt64 {
    if (value == 0u64 || declaring == 0u64) { return 0u64 }
    unsafe {
        let words = CPointer<UInt64>(CPointer<UInt8>() + Int64(value))
        if (words.read(0) != 1u64 || words.read(1) != 42u64) { return 1u64 }
        if (words.read(2) != 0u64 || words.read(3) != 0u64) { return 2u64 }
    }
    return 3u64
}

@C
func inspectPair(value: UInt64, arg: UInt64, declaring: UInt64): UInt64 {
    if (value == arg || unsafe { inspectRecord(value, declaring) } != 3u64) { return 0u64 }
    return unsafe { inspectRecord(arg, declaring) }
}

@C
func inspectRoots(value: UInt64, arg: UInt64, _: UInt64): UInt64 {
    if (value == 0u64 || arg == 0u64 || value == arg) { return 0u64 }
    unsafe {
        let a = CPointer<UInt64>(CPointer<UInt8>() + Int64(value))
        let b = CPointer<UInt64>(CPointer<UInt8>() + Int64(arg))
        if (a.read(0) != 1u64 || a.read(1) != b.read(1)) { return 0u64 }
        let probe = CJ_MCC_CreateExportHandle(a.read(1))
        let _ = CJ_MCC_RemoveExportedRef(probe)
        return probe
    }
}

func checkRoots(p: CPointer<UInt64>, method: UInt64, obj: UInt64, view: UInt64): Bool {
    let payload = Array<UInt64>(4, repeat: 0u64)
    unsafe {
        let borrow = acquireArrayRawData(payload)
        let ref = UInt64(borrow.pointer.toUIntNative()) - 16u64
        // Reserve two known free-list slots. Both must be busy during the
        // call and available again afterward, even for the same referent.
        let first = CJ_MCC_CreateExportHandle(ref)
        let second = CJ_MCC_CreateExportHandle(ref)
        let _ = CJ_MCC_RemoveExportedRef(second)
        let _ = CJ_MCC_RemoveExportedRef(first)
        let callback: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = inspectRoots
        p.write(2, UInt64(CPointer<Unit>(callback).toUIntNative()))
        p.write(34, ref)
        p.write(81, (16u64 << 32) | 0x117u64)
        p.write(82, (1u64 << 63) | 2u64) // constructor owns the bitmap
        let during = CJ_MCC_ApplyCJInstanceMethod(method, obj, view)
        let after1 = CJ_MCC_CreateExportHandle(ref)
        let after2 = CJ_MCC_CreateExportHandle(ref)
        let _ = CJ_MCC_RemoveExportedRef(after2)
        let _ = CJ_MCC_RemoveExportedRef(after1)
        releaseArrayRawData(borrow)
        let mask = 0xffff_ffffu64
        return during != 0u64 && during != !0u64 &&
            (during & mask) != (first & mask) && (during & mask) != (second & mask) &&
            (after1 & mask) == (first & mask) && (after2 & mask) == (second & mask)
    }
}

@C
func inspectTag(tag: UInt64, _: UInt64): UInt64 { return tag }

@C
func inspectMut(value: UInt64, base: UInt64, declaring: UInt64): UInt64 {
    if (base != 0u64 || declaring == 0u64 || value == 0u64) { return 0u64 }
    unsafe {
        let words = CPointer<UInt64>(CPointer<UInt8>() + Int64(value))
        if (words.read(0) != 1u64) { return 0u64 }
        words.write(0, 77u64)
    }
    return 4u64
}

main(): Int64 {
    var storage = VArray<UInt64, $96>(repeat: 0u64)
    unsafe {
        let p = CPointer<UInt64>(inout storage)
        let method = UInt64(p.toUIntNative())
        let ti = method + 128u64
        let obj = method + 256u64
        let info = method + 320u64
        let result = method + 512u64
        let ctor = method + 640u64
        let recordFn: CFunc<(UInt64, UInt64) -> UInt64> = inspectRecord
        let tagFn: CFunc<(UInt64, UInt64) -> UInt64> = inspectTag
        let mutFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = inspectMut
        p.write(2, UInt64(CPointer<Unit>(recordFn).toUIntNative()))
        p.write(3, result)
        p.write(5, ti)
        p.write(65, 128u64) // reference result, passed through by the stub
        p.write(17, (32u64 << 32) | 23u64)
        p.write(27, info)
        p.write(32, ti)
        p.write(33, 1u64)
        p.write(34, 42u64)
        p.write(35, 99u64)
        p.write(36, 99u64)
        p.write(40, 64u64) // self-relative constructor table
        p.write(41, (2u64 << 32) | 0x10000u64)
        p.write(51, ctor)
        p.write(81, (16u64 << 32) | 23u64)
        p.write(88, ti)
        let record = CJ_MCC_ApplyCJInstanceMethod(method, obj, 0u64)
        let pairFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = inspectPair
        let view = method + 424u64
        p.write(1, 1u64 << 32) // one actual parameter
        p.write(2, UInt64(CPointer<Unit>(pairFn).toUIntNative()))
        p.write(6, 48u64) // self-relative ParameterInfo
        p.write(14, ti)
        p.write(53, method + 448u64)
        p.write(55, 1u64)
        p.write(57, 1u64)
        p.write(58, obj)
        let pair = CJ_MCC_ApplyCJInstanceMethod(method, obj, view)
        let roots = checkRoots(p, method, obj, view)
        p.write(1, 0u64)
        p.write(2, UInt64(CPointer<Unit>(recordFn).toUIntNative()))
        p.write(33, 2u64)
        let invalid = CJ_MCC_ApplyCJInstanceMethod(method, obj, 0u64)
        p.write(33, 1u64)
        p.write(41, (2u64 << 32) | 0x2000u64)
        p.write(2, UInt64(CPointer<Unit>(tagFn).toUIntNative()))
        let tag = CJ_MCC_ApplyCJInstanceMethod(method, obj, 0u64)
        p.write(1, 1u64 << 48) // one generic parameter
        p.write(58, method + 480u64)
        p.write(61, 255u64) // unresolved type variable
        let unbound = CJ_MCC_ApplyCJGenericInstanceMethod(method, obj, view, 0u64)
        p.write(58, ti)
        let concrete = CJ_MCC_ApplyCJGenericInstanceMethod(method, obj, view, 0u64)
        p.write(17, (16u64 << 32) | 22u64)
        p.write(1, 0x800u64) // mut
        p.write(2, UInt64(CPointer<Unit>(mutFn).toUIntNative()))
        let mutResult = CJ_MCC_ApplyCJInstanceMethod(method, obj, 0u64)
        println("record=${record} invalid=${invalid} tag=${tag} mut=${mutResult}")
        println("roots=${roots} pair=${pair} unbound=${unbound} concrete=${concrete}")
        if (!roots || pair != 3u64 || unbound != 0u64 || concrete != 1u64) { return 1 }
        if (record != 3u64 || invalid != 0u64 || tag != 1u64 || mutResult != 4u64 || p.read(33) != 1u64) {
            return 1
        }
    }
    return 0
}
