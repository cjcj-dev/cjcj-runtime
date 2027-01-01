// Linked only by run_address_wait.sh. Exercise the iOS condition table against
// pthread functions that fail on request and count live objects.
package ios_address_wait_test

import rt_sys.{osAddrWait32, osAddrWakeAll32, KernelTimespec, SYS_ENOMEM, SYS_EINVAL, SYS_ETIMEDOUT}

var table = VArray<UInt64, $2048>(repeat: 0u64)
var mapFails = false
var maps = 0i32
var mutexes = 0i32
var conds = 0i32
var mutexInits = 0i32
var condInits = 0i32
var failMutexInit = 0i32
var failCondInit = 0i32
var lockResult = 0i32
var waitResult = 0i32
var wakeResult = 0i32
var clockResult = 0i32
var locked = 0i32
var errorNumber = 22i32

@C func cj_atomic_load_u32(p: CPointer<UInt32>, _: Int32): UInt32 { return unsafe { p.read() } }
@C func cj_atomic_load_u64(p: CPointer<UInt64>, _: Int32): UInt64 { return unsafe { p.read() } }
@C func cj_atomic_cas_u64(p: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    let old = unsafe { p.read() }
    if (old == expected) { unsafe { p.write(desired) } }
    return old
}

@C func __error(): CPointer<Int32> { return unsafe { CPointer<Int32>(inout errorNumber) } }
@C func mmap(_: UInt64, _: UIntNative, _: Int32, _: Int32, _: Int32, _: IntNative): UInt64 {
    if (mapFails) { return !0u64 }
    maps += 1i32
    return UInt64(unsafe { CPointer<UInt64>(inout table).toUIntNative() })
}
@C func munmap(_: UInt64, _: UIntNative): Int32 { maps -= 1i32; return 0i32 }
@C func sched_yield(): Int32 { return 0i32 }
@C func clock_gettime(_: Int32, _: CPointer<KernelTimespec>): Int32 { return clockResult }

@C func pthread_mutex_init(_: CPointer<UInt8>, _: CPointer<UInt8>): Int32 {
    mutexInits += 1i32
    if (mutexInits == failMutexInit) { return 12i32 }
    mutexes += 1i32
    return 0i32
}
@C func pthread_cond_init(_: CPointer<UInt8>, _: CPointer<UInt8>): Int32 {
    condInits += 1i32
    if (condInits == failCondInit) { return 12i32 }
    conds += 1i32
    return 0i32
}
@C func pthread_mutex_destroy(_: CPointer<UInt8>): Int32 { mutexes -= 1i32; return 0i32 }
@C func pthread_cond_destroy(_: CPointer<UInt8>): Int32 { conds -= 1i32; return 0i32 }
@C func pthread_mutex_lock(_: CPointer<UInt8>): Int32 {
    if (lockResult == 0i32) { locked += 1i32 }
    return lockResult
}
@C func pthread_mutex_unlock(_: CPointer<UInt8>): Int32 { locked -= 1i32; return 0i32 }
@C func pthread_cond_wait(_: CPointer<UInt8>, _: CPointer<UInt8>): Int32 { return waitResult }
@C func pthread_cond_timedwait(_: CPointer<UInt8>, _: CPointer<UInt8>, _: CPointer<KernelTimespec>): Int32 { return waitResult }
@C func pthread_cond_broadcast(_: CPointer<UInt8>): Int32 { return wakeResult }

@OverflowWrapping
func released(): Bool { return maps == 0i32 && mutexes == 0i32 && conds == 0i32 }

@C
@OverflowWrapping
public func cjAddressWaitTest(): Int32 {
    var word = 0u32
    let p = unsafe { CPointer<UInt32>(inout word) }
    mapFails = true
    if (osAddrWait32(p, 0u32, 0u64) != -SYS_ENOMEM || osAddrWakeAll32(p) != -SYS_ENOMEM) { return 10i32 }
    mapFails = false
    // A partly built table is taken down again and the next call retries.
    failMutexInit = 5i32
    if (osAddrWait32(p, 0u32, 0u64) != -SYS_ENOMEM || !released()) { return 11i32 }
    mutexInits = 0i32
    condInits = 0i32
    failMutexInit = 0i32
    failCondInit = 3i32
    if (osAddrWakeAll32(p) != -SYS_ENOMEM || !released()) { return 12i32 }
    failCondInit = 0i32
    if (osAddrWakeAll32(p) != 1i32 || maps != 1i32 || mutexes != 64i32 || conds != 64i32) { return 13i32 }
    if (osAddrWait32(p, 0u32, 0u64) != 0i32 || osAddrWait32(p, 1u32, 0u64) != 0i32) { return 14i32 }
    waitResult = 22i32
    if (osAddrWait32(p, 0u32, 0u64) != -SYS_EINVAL || osAddrWait32(p, 0u32, 5u64) != -SYS_EINVAL) { return 15i32 }
    waitResult = 60i32
    if (osAddrWait32(p, 0u32, 5u64) != -SYS_ETIMEDOUT) { return 16i32 }
    clockResult = -1i32
    if (osAddrWait32(p, 0u32, 5u64) != -SYS_EINVAL) { return 17i32 }
    wakeResult = 22i32
    if (osAddrWakeAll32(p) != -SYS_EINVAL) { return 18i32 }
    if (locked != 0i32) { return 19i32 }
    lockResult = 22i32
    if (osAddrWait32(p, 0u32, 0u64) != -SYS_EINVAL || osAddrWakeAll32(p) != -SYS_EINVAL) { return 20i32 }
    return if (locked == 0i32) { 0i32 } else { 21i32 }
}
