// Live managed test verifying CJThreadKeyCreate/Set/Get and RunCJTaskWithLocal
// inside an active Cangjie M:N runtime.
import std.sync.*

@C
struct CJThreadSpecificData {
    var key: UInt32
    var value: UIntNative
    init(key: UInt32, value: UIntNative) {
        this.key = key
        this.value = value
    }
}

type TaskFn = CFunc<(CPointer<Unit>) -> CPointer<Unit>>
type DtorFn = CFunc<(CPointer<Unit>) -> Unit>

foreign func CJThreadKeyCreate(key: CPointer<UInt32>, destructor: DtorFn): Int32
foreign func CJThreadSetspecific(key: UInt32, value: UIntNative): Int32
foreign func CJThreadGetspecific(key: UInt32): UIntNative
foreign func RunCJTaskWithLocal(fn: TaskFn, arg: CPointer<Unit>, data: CPointer<CJThreadSpecificData>, num: Int32): CPointer<Unit>
foreign func GetTaskRet(handle: CPointer<Unit>, ret: CPointer<UIntNative>): Int32
foreign func ReleaseHandle(handle: CPointer<Unit>): Unit

var gKey: UInt32 = 0u32
let gDtorHits = AtomicInt64(0)
let gDtorXor = AtomicUInt64(0)

@C
func onDestroy(ptr: CPointer<Unit>): Unit {
    gDtorHits.fetchAdd(1)
    gDtorXor.fetchXor(UInt64(ptr.toUIntNative()))
}

@C
func taskBody(arg: CPointer<Unit>): CPointer<Unit> {
    let initial = unsafe { CJThreadGetspecific(gKey) }
    let expected = UInt64(arg.toUIntNative())
    if (UInt64(initial) != expected) {
        return unsafe { CPointer<Unit>(CPointer<UInt8>() + 1) }
    }
    let updated = UIntNative(expected ^ 0xFF00u64)
    if (unsafe { CJThreadSetspecific(gKey, updated) } != 0i32) {
        return unsafe { CPointer<Unit>(CPointer<UInt8>() + 2) }
    }
    if (unsafe { CJThreadGetspecific(gKey) } != updated) {
        return unsafe { CPointer<Unit>(CPointer<UInt8>() + 3) }
    }
    return unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(updated)) }
}

func check(what: String, ok: Bool): Unit {
    if (!ok) { throw Exception(what) }
}

main(): Int64 {
    var key: UInt32 = 0xDEADBEEFu32
    check("create key", unsafe { CJThreadKeyCreate(inout key, onDestroy) } == 0i32)
    check("key overwritten from sentinel", key != 0xDEADBEEFu32)
    gKey = key

    // Round-trip on main CJThread.
    check("initial main value is null", unsafe { CJThreadGetspecific(key) } == 0)
    check("set main value", unsafe { CJThreadSetspecific(key, UIntNative(0x42420001u64)) } == 0i32)
    check("get main value", unsafe { CJThreadGetspecific(key) } == UIntNative(0x42420001u64))

    // Reject invalid key on set.
    check("invalid key rejected", unsafe { CJThreadSetspecific(99u32, UIntNative(1u64)) } != 0i32)

    // Launch two tasks with distinct initial locals via RunCJTaskWithLocal.
    let v1: UInt64 = 0x1000_00A1u64
    let v2: UInt64 = 0x2000_00B2u64
    var d1 = CJThreadSpecificData(key, UIntNative(v1))
    var d2 = CJThreadSpecificData(key, UIntNative(v2))
    let h1 = unsafe { RunCJTaskWithLocal(taskBody, CPointer<Unit>(CPointer<UInt8>() + Int64(v1)), inout d1, 1i32) }
    d1.value = 0
    let h2 = unsafe { RunCJTaskWithLocal(taskBody, CPointer<Unit>(CPointer<UInt8>() + Int64(v2)), inout d2, 1i32) }
    d2.value = 0
    check("handle1 non-null", !h1.isNull())
    check("handle2 non-null", !h2.isNull())

    var r1: UIntNative = 0
    var r2: UIntNative = 0
    check("join1", unsafe { GetTaskRet(h1, inout r1) } == 0i32)
    check("join2", unsafe { GetTaskRet(h2, inout r2) } == 0i32)
    unsafe {
        ReleaseHandle(h1)
        ReleaseHandle(h2)
    }

    let u1 = v1 ^ 0xFF00u64
    let u2 = v2 ^ 0xFF00u64
    check("ret1 matches mutated local", UInt64(r1) == u1)
    check("ret2 matches mutated local", UInt64(r2) == u2)
    check("main local preserved", unsafe { CJThreadGetspecific(key) } == UIntNative(0x42420001u64))
    check("destructors ran twice", gDtorHits.load() == 2)
    check("destructors saw mutated values", gDtorXor.load() == (u1 ^ u2))
    println("ok")
    return 0
}
