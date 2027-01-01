// Darwin TLS, thread creation, signals and `ucontext` access.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// POSIX TLS, OS Thread Creation & Signal / Darwin ucontext Introspection
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsKeyAlloc(): UInt32 {
    var key = 0u64
    let r = unsafe { pthread_key_create(CPointer<UInt64>(inout key), 0u64) }
    return if (r == 0i32) { UInt32(key) } else { 0xFFFF_FFFFu32 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsGet(key: UInt32): UInt64 { return unsafe { pthread_getspecific(UInt64(key)) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsSet(key: UInt32, value: UInt64): Bool {
    return unsafe { pthread_setspecific(UInt64(key), value) } == 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysThreadSelf(): UInt64 { return unsafe { pthread_self() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadCreate(outThread: CPointer<UInt64>, stackSize: UInt64,
    startRoutine: UInt64, arg: UInt64): SysResult {
    // 64-bit Darwin `pthread_attr_t` is 64 bytes (`long __sig` + `char __opaque[56]`).
    var attrBuf: VArray<UInt64, $8> = VArray<UInt64, $8>(repeat: 0u64)
    let attrPtr = unsafe { CPointer<UInt8>(inout attrBuf) }
    var rc = unsafe { pthread_attr_init(attrPtr) }
    if (rc != 0i32) { return SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
    if (stackSize > 0u64) {
        let _ = unsafe { pthread_attr_setstacksize(attrPtr, UIntNative(stackSize)) }
    }
    rc = unsafe { pthread_create(outThread, attrPtr, startRoutine, arg) }
    let _ = unsafe { pthread_attr_destroy(attrPtr) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadJoin(thread: UInt64, outRet: CPointer<UInt64>): SysResult {
    let rc = unsafe { pthread_join(thread, outRet) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadDetach(thread: UInt64): SysResult {
    let rc = unsafe { pthread_detach(thread) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadSetName(namePtr: CPointer<UInt8>): SysResult {
    let rc = unsafe { pthread_setname_np(namePtr) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigaction(sig: Int32, act: CPointer<DarwinSigaction>, oldAct: CPointer<DarwinSigaction>): SysResult {
    let r = unsafe { sigaction(sig, act, oldAct) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigaltstack(ss: CPointer<DarwinStackT>, oldSs: CPointer<DarwinStackT>): SysResult {
    let r = unsafe { sigaltstack(ss, oldSs) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigprocmask(how: Int32, set: CPointer<UInt32>, oldSet: CPointer<UInt32>): SysResult {
    let r = unsafe { sigprocmask(how, set, oldSet) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPthreadKill(thread: UInt64, sig: Int32): SysResult {
    let rc = unsafe { pthread_kill(thread, sig) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

// Darwin `ucontext_t` (`struct __darwin_ucontext`) layout on 64-bit arm64 & x86_64:
//   uc_onstack@0 (4B), uc_sigmask@4 (4B), uc_stack@8 (24B), uc_link@32 (8B),
//   uc_mcsize@40 (8B), uc_mcontext@48 (8B -> `struct __darwin_mcontext64*`).
@When[os == "macOS" || os == "iOS"]
public const DARWIN_UCONTEXT_OFF_MCONTEXT: UInt64 = 48u64

// arm64 `__darwin_mcontext64`: `__es` (16B @ +0: `__far@0`, `__esr@8`, `__exception@12`),
// `__ss` (`__darwin_arm_thread_state64` @ +16: `__x[0..28]@16..240`, `__fp@248`, `__lr@256`, `__sp@264`, `__pc@272`).
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_FAULT_ADDR: UInt64 = 0u64
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_TLS_REG: UInt64 = 240u64    // __ss.__x[28]
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_FP: UInt64 = 248u64         // __ss.__fp (x29)
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_LR: UInt64 = 256u64         // __ss.__lr (x30)
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_SP: UInt64 = 264u64         // __ss.__sp
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_PC: UInt64 = 272u64         // __ss.__pc

// x86_64 `__darwin_mcontext64`: `__es` (16B @ +0: `__trapno@0`, `__cpu@2`, `__err@4`, `__faultvaddr@8`),
// `__ss` (`__darwin_x86_thread_state64` @ +16: `__rbp@64`, `__rsp@72`, `__r15@136`, `__rip@144`).
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_FAULT_ADDR: UInt64 = 8u64
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_FP: UInt64 = 64u64          // __ss.__rbp
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_SP: UInt64 = 72u64          // __ss.__rsp
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_TLS_REG: UInt64 = 136u64    // __ss.__r15
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_PC: UInt64 = 144u64         // __ss.__rip
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_LR: UInt64 = 0u64           // x86_64 has no LR register

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDarwinUcontextMcontext(uctx: UInt64): UInt64 {
    if (uctx == 0u64) { return 0u64 }
    return darwinReadU64(uctx + DARWIN_UCONTEXT_OFF_MCONTEXT)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetPc(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_PC) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextSetPc(uctx: UInt64, pc: UInt64): Bool {
    let mc = sysDarwinUcontextMcontext(uctx)
    if (mc == 0u64) { return false }
    darwinWriteU64(mc + DARWIN_MCONTEXT_OFF_PC, pc)
    return true
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetSp(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_SP) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetFp(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_FP) } else { 0u64 }
}

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetLr(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_LR) } else { 0u64 }
}

@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetLr(uctx: UInt64): UInt64 {
    let _ = uctx
    return 0u64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetTlsReg(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_TLS_REG) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetFaultAddr(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_FAULT_ADDR) } else { 0u64 }
}
