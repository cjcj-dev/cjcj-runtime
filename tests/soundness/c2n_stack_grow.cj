foreign func getpid(): Int32

// Step down in small stack increments so C2NStub is entered across every offset
// relative to the 16 KiB / 32 KiB / 64 KiB stack guards (non-tail recursion).
func sweepC2n(depth: Int64, target: Int64): Int64 {
    var pad: VArray<UInt64, $8> = VArray<UInt64, $8>(repeat: UInt64(depth))
    let p = unsafe { getpid() }
    if (p <= 0) { return -1 }
    if (depth >= target) { return Int64(pad[0]) }
    let sub = sweepC2n(depth + 1, target)
    return if (sub == target && pad[0] == UInt64(depth)) { sub } else { -1 }
}

func exhaustOnC2n(depth: Int64): Int64 {
    var buf: VArray<UInt64, $128> = VArray<UInt64, $128>(repeat: UInt64(depth))
    let p = unsafe { getpid() }
    if (p <= 0) { return -1 }
    let sub = exhaustOnC2n(depth + 1)
    return sub + Int64(buf[0] & 1u64)
}

main(): Int64 {
    // Part A: Sweeping C2N calls across 16 KiB / 32 KiB / 64 KiB / 128 KiB guards
    // must grow the stack in-place and return cleanly.
    let f1 = spawn {
        return sweepC2n(0, 1200) == 1200
    }
    if (!f1.get()) {
        println("FAIL: spawn sweepC2n returned wrong value")
        return 1
    }

    // Also test on the main CJThread directly (same path as cjc).
    if (sweepC2n(0, 1200) != 1200) {
        println("FAIL: main sweepC2n returned wrong value")
        return 2
    }

    // Part B: Genuine 8 MiB stack exhaustion on a C2N call must raise a catchable
    // StackOverflowError (never SIGSEGV).
    let f2 = spawn {
        var caught = false
        try {
            let _ = exhaustOnC2n(0)
        } catch (_: StackOverflowError) {
            caught = true
        }
        return caught
    }
    if (!f2.get()) {
        println("FAIL: StackOverflowError not caught")
        return 3
    }

    println("PASS: c2n_stack_grow (Part A sweep + Part B catchable StackOverflowError)")
    return 0
}
