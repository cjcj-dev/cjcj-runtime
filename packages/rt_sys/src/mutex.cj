// Native mutex objects embedded in structures that the scheduler shares with other libraries.

package rt_sys

@When[os == "Linux" || env == "ohos"]
@FastNative
foreign {
    func pthread_mutex_init(mutex: CPointer<UInt8>, attr: CPointer<UInt8>): Int32
    func pthread_mutex_destroy(mutex: CPointer<UInt8>): Int32
    func pthread_mutexattr_init(attr: CPointer<UInt8>): Int32
    func pthread_mutexattr_settype(attr: CPointer<UInt8>, kind: Int32): Int32
    func pthread_mutexattr_destroy(attr: CPointer<UInt8>): Int32
}

@When[os == "Linux" || env == "ohos"]
const MUTEX_RECURSIVE: Int32 = 1i32
@When[os == "macOS" || os == "iOS"]
const MUTEX_RECURSIVE: Int32 = 2i32

// pthread functions return a positive error number instead of setting errno.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pthreadStatus(rc: Int32): Int32 { return -rc }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pthreadStatus(rc: Int32): Int32 { return if (rc == 0i32) { 0i32 } else { -darwinNormalizeErrno(rc) } }

// Initialize the mutex at `mutex`. Returns 0 or a negated errno; on failure there is nothing to destroy.
@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysMutexInit(mutex: UInt64, recursive: Bool): Int32 {
    if (mutex == 0u64) { return -SYS_EINVAL }
    let object = unsafe { CPointer<UInt8>() + Int64(mutex) }
    if (!recursive) { return pthreadStatus(unsafe { pthread_mutex_init(object, CPointer<UInt8>()) }) }
    // Larger than pthread_mutexattr_t on every supported libc.
    var attr = VArray<UInt64, $8>(repeat: 0u64)
    var rc = unsafe { pthread_mutexattr_init(CPointer<UInt8>(inout attr)) }
    if (rc != 0i32) { return pthreadStatus(rc) }
    rc = unsafe { pthread_mutexattr_settype(CPointer<UInt8>(inout attr), MUTEX_RECURSIVE) }
    if (rc == 0i32) { rc = unsafe { pthread_mutex_init(object, CPointer<UInt8>(inout attr)) } }
    let _ = unsafe { pthread_mutexattr_destroy(CPointer<UInt8>(inout attr)) }
    return pthreadStatus(rc)
}

// Returns 0 or a negated errno. A busy mutex stays valid.
@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysMutexDestroy(mutex: UInt64): Int32 {
    if (mutex == 0u64) { return -SYS_EINVAL }
    return pthreadStatus(unsafe { pthread_mutex_destroy(CPointer<UInt8>() + Int64(mutex)) })
}

// A critical section takes 40 bytes on Win64 and is always recursive.
@When[os == "Windows"]
@FastNative
foreign {
    func InitializeCriticalSectionEx(section: UInt64, spinCount: UInt32, flags: UInt32): Int32
    func DeleteCriticalSection(section: UInt64): Unit
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysMutexInit(mutex: UInt64, _: Bool): Int32 {
    if (mutex == 0u64) { return -SYS_EINVAL }
    if (unsafe { InitializeCriticalSectionEx(mutex, 0u32, 0u32) } != 0i32) { return 0i32 }
    return sysWindowsError().valI32()
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysMutexDestroy(mutex: UInt64): Int32 {
    if (mutex == 0u64) { return -SYS_EINVAL }
    unsafe { DeleteCriticalSection(mutex) }
    return 0i32
}
