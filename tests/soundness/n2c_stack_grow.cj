// Exercise stack growth across CJ_MCC_N2CStub on a 16 KiB initial M:N stack.
// Invoking a @C comparator from native libc `qsort` forces a genuine C->N2CStub
// entry that the compiler cannot devirtualize. With MRT_SetNativeStackPin on a
// stable stack, >32 KiB of managed recursion inside the callback must grow the
// stack in place rather than throwing StackOverflowError.

foreign func qsort(
    base: CPointer<Int64>,
    nmemb: UIntNative,
    size: UIntNative,
    compar: CFunc<(CPointer<Int64>, CPointer<Int64>) -> Int32>
): Unit

var g_checksum: Int64 = 0
var g_calls: Int64 = 0
var g_nestedCalls: Int64 = 0

func consumeStack(depth: Int64, seed: Int64): Int64 {
    var frame = VArray<UInt64, $64>(repeat: UInt64(depth + seed))
    if (depth <= 0) {
        return Int64(frame[0])
    }
    let inner = consumeStack(depth - 1, seed)
    return inner + Int64(frame[depth & 63])
}

func expectedSum(depth: Int64, seed: Int64): Int64 {
    return (depth + 1) * seed + depth * (depth + 1) / 2
}

@C
func deepCompare(a: CPointer<Int64>, b: CPointer<Int64>): Int32 {
    // 96 frames * >512 B/frame > 48 KiB (> 32 KiB on a 16 KiB initial M:N stack)
    g_checksum = consumeStack(96, 1)
    g_calls += 1
    let va = unsafe { a.read() }
    let vb = unsafe { b.read() }
    if (va < vb) { return -1i32 }
    if (va > vb) { return 1i32 }
    return 0i32
}

@C
func nestedCompare(a: CPointer<Int64>, b: CPointer<Int64>): Int32 {
    let part = consumeStack(48, 2)
    var inner: VArray<Int64, $2> = [20, 10]
    unsafe {
        qsort(CPointer<Int64>(inout inner), UIntNative(2), UIntNative(8), deepCompare)
    }
    if (inner[0] != 10 || inner[1] != 20) {
        return 0i32
    }
    g_checksum = part + g_checksum
    g_nestedCalls += 1
    let va = unsafe { a.read() }
    let vb = unsafe { b.read() }
    if (va < vb) { return -1i32 }
    if (va > vb) { return 1i32 }
    return 0i32
}

main(): Int64 {
    let wantDeep = expectedSum(96, 1)
    let wantNested = expectedSum(48, 2) + wantDeep

    // 1. Direct native->managed @C callback on main M:N CJThread (16 KiB stack)
    var arr1: VArray<Int64, $4> = [4, 2, 3, 1]
    unsafe {
        qsort(CPointer<Int64>(inout arr1), UIntNative(4), UIntNative(8), deepCompare)
    }
    if (arr1[0] != 1 || arr1[1] != 2 || arr1[2] != 3 || arr1[3] != 4) { return 1 }
    if (g_calls == 0 || g_checksum != wantDeep) { return 2 }

    // 2. Nested N2CStub -> managed -> C2NStub -> N2CStub on main M:N CJThread
    var arr2: VArray<Int64, $2> = [9, 5]
    unsafe {
        qsort(CPointer<Int64>(inout arr2), UIntNative(2), UIntNative(8), nestedCompare)
    }
    if (arr2[0] != 5 || arr2[1] != 9) { return 3 }
    if (g_nestedCalls == 0 || g_checksum != wantNested) { return 4 }

    // 3. Fresh spawned M:N CJThread with 16 KiB initial stack entering CJ_MCC_N2CStub
    let fut = spawn {
        var arr3: VArray<Int64, $4> = [8, 6, 7, 5]
        unsafe {
            qsort(CPointer<Int64>(inout arr3), UIntNative(4), UIntNative(8), deepCompare)
        }
        return arr3[0] == 5 && arr3[1] == 6 && arr3[2] == 7 && arr3[3] == 8
    }
    if (!fut.get()) { return 5 }

    // 4. Normal managed stack growth after exiting N2CStub remains healthy
    if (consumeStack(96, 3) != expectedSum(96, 3)) { return 6 }

    return 0
}
