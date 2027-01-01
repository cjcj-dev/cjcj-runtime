// Linked only by run_address_wait.sh. Exercise the macOS address-wake
// functions against a recording __ulock_wake.
package macos_address_wait_test

import rt_sys.{
    osAddrWakeOne32, osAddrWakeAll32, SYS_EINTR,
    DARWIN_UL_COMPARE_AND_WAIT, DARWIN_ULF_WAKE_ALL, DARWIN_ULF_NO_ERRNO
}

var calls = 0i32
var interrupts = 0i32
var finalResult = 0i32
var expectedOp = 0u32
var expectedAddr = 0u64
var badCall = false

// With ULF_NO_ERRNO the kernel returns the negated errno directly.
@C
@OverflowWrapping
func __ulock_wake(op: UInt32, addr: UInt64, value: UInt64): Int32 {
    calls += 1i32
    if (op != expectedOp || addr != expectedAddr || value != 0u64) { badCall = true }
    if (interrupts > 0i32) {
        interrupts -= 1i32
        return -SYS_EINTR
    }
    return finalResult
}

@OverflowWrapping
func wake(all: Bool, eintr: Int32, result: Int32, word: CPointer<UInt32>): Int32 {
    calls = 0i32
    interrupts = eintr
    finalResult = result
    expectedOp = DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO
    if (all) { expectedOp = expectedOp | DARWIN_ULF_WAKE_ALL }
    expectedAddr = UInt64(word.toUIntNative())
    return if (all) { osAddrWakeAll32(word) } else { osAddrWakeOne32(word) }
}

@C
@OverflowWrapping
public func cjAddressWaitTest(): Int32 {
    var word = 0u32
    let p = unsafe { CPointer<UInt32>(inout word) }
    // An interrupted wake woke nobody, so it has to be issued again.
    if (wake(false, 2i32, 1i32, p) != 1i32 || calls != 3i32) { return 10i32 }
    if (wake(true, 2i32, 5i32, p) != 5i32 || calls != 3i32) { return 11i32 }
    // ENOENT means that there was no waiter. Do not retry it.
    if (wake(false, 0i32, -2i32, p) != 0i32 || calls != 1i32) { return 12i32 }
    if (wake(true, 0i32, -2i32, p) != 0i32 || calls != 1i32) { return 13i32 }
    // Every other failure reaches the caller.
    if (wake(false, 1i32, -22i32, p) != -22i32 || calls != 2i32) { return 15i32 }
    if (wake(true, 0i32, -14i32, p) != -14i32 || calls != 1i32) { return 16i32 }
    return if (badCall) { 14i32 } else { 0i32 }
}
