// Linked only by run_address_wait.sh. Exercise the Windows address wait and mutex
// functions against scripted system calls.
package windows_address_wait_test

import rt_sys.{osAddrWait32, sysMutexInit, SYS_ETIMEDOUT}

var succeeds = 0i32
var lastError = 0u32

@C
func WaitOnAddress(_: UInt64, _: UInt64, _: UIntNative, _: UInt32): Int32 { return succeeds }

@C
func InitializeCriticalSectionEx(_: UInt64, _: UInt32, _: UInt32): Int32 { return succeeds }

@C
func GetLastError(): UInt32 { return lastError }

@OverflowWrapping
func wait(ok: Int32, err: UInt32): Int32 {
    var word = 0u32
    succeeds = ok
    lastError = err
    return osAddrWait32(unsafe { CPointer<UInt32>(inout word) }, 0u32, 1_000_000u64)
}

@C
@OverflowWrapping
public func cjAddressWaitTest(): Int32 {
    // The last error is stale after a successful wait.
    if (wait(1i32, 87u32) != 0i32) { return 10i32 }
    if (wait(0i32, 1460u32) != -SYS_ETIMEDOUT) { return 11i32 }
    // ERROR_INVALID_PARAMETER and ERROR_NOT_ENOUGH_MEMORY are neither wakeups nor timeouts.
    if (wait(0i32, 87u32) != -87i32) { return 12i32 }
    if (wait(0i32, 8u32) != -8i32) { return 13i32 }
    if (sysMutexInit(8u64, true) != -8i32) { return 14i32 }
    succeeds = 1i32
    return sysMutexInit(8u64, true)
}
