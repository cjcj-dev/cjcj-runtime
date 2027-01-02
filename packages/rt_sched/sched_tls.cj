// Carrier TLS, CJThread keys and fallback storage for foreign threads.

package rt_sched

import rt_asm.asmCallFn3
import rt_sys.{vmemCommitAnon, vmemRelease, sysGetTid, sysCarrierTls, sysCarrierTid, sysNativeCarrierTls}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicCasValU64 as memCasU64,
    atomicFetchAddU64 as memAddU64
}

// Thread-Local Data (`ThreadLocalData*`) Accessors

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func schedGetTls(): UInt64 {
    let fnPtr = g_getTlsFunc
    if (fnPtr != 0u64) {
        if (fnPtr == g_nativeCarrierTlsFn) {
            return sysNativeCarrierTls()
        }
        return asmCallFn3(fnPtr, 0u64, 0u64, 0u64)
    }
    return rtHook(SCHED_HOOK_GET_TLS, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetCJThread(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    return rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetCJThread(cjt: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_CJTHREAD_OFFSET), cjt)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsCJThreadSlotAddr(): UInt64 {
    let tls = schedGetTls()
    return tls + UInt64(TLD_CJTHREAD_OFFSET)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetSchedule(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    let schedule = rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET))
    // A standalone carrier publishes only the native Schedule prefix. It
    // does not own a cooperative scheduler or any of its internal queues.
    return if (schedule == tls + CARRIER_SCHEDULE) { 0u64 } else { schedule }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetSchedule(sch: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_SCHEDULE_OFFSET), sch)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetProtectAddr(addr: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), addr)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetPreemptFlag(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    return memLdU64(u64ToU64Ptr(tls + UInt64(TLD_PREEMPT_FLAG_OFFSET)), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetPreemptFlag(v: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        memStU64(u64ToU64Ptr(tls + UInt64(TLD_PREEMPT_FLAG_OFFSET)), v, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func curThread(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    return rawReadU64(cjt + CJT_OFF_THREAD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func curProcessor(): UInt64 {
    let thr = curThread()
    if (thr == 0u64) { return 0u64 }
    return rawReadU64(thr + THR_OFF_PROCESSOR)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func procAt(sch: UInt64, idx: UInt64): UInt64 {
    return rawReadU64(sch + SCH_OFF_PROC_GROUP) + idx * PROC_TOTAL_SIZE
}

// CJThreadKey (Thread-Local Storage Keys on CJThread)

const CJTHREAD_DESTRUCTOR_ITERATIONS: UInt32 = 4u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveKeyCreate(keyOut: UInt64, destructor: UInt64): Int32 {
    if (keyOut == 0u64) { return ERRNO_SCHD_CJTHREAD_KEY_INVALID }
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysLock).toUIntNative() })
    let keysBase = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysAbi).toUIntNative() })
    let countPtr = u64ToU32Ptr(keysBase)
    spinLockAddr(lockAddr)
    let idx = memLdU32(countPtr, MEMORY_ORDER_ACQUIRE)
    if (idx >= CJTHREAD_KEYS_MAX) {
        spinUnlockAddr(lockAddr)
        return ERRNO_SCHD_CJTHREAD_KEY_FULL
    }
    // Publish destructor before advancing key count so acquire readers never
    // observe a live key with an uninitialized destructor slot.
    memStU64(u64ToU64Ptr(keysBase + (UInt64(idx) + 1u64) * 8u64), destructor, MEMORY_ORDER_RELEASE)
    memStU32(countPtr, idx + 1u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    rawWriteU32(keyOut, idx)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetSpecific(key: UInt32, value: UInt64): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    let cnt = memLdU32(unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }, MEMORY_ORDER_ACQUIRE)
    if (key >= CJTHREAD_KEYS_MAX || key >= cnt) { return ERRNO_SCHD_CJTHREAD_KEY_INVALID }
    rawWriteU64(cjt + CJT_OFF_LOCAL_DATA + UInt64(key) * 8u64, value)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetSpecific(key: UInt32): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let cnt = memLdU32(unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }, MEMORY_ORDER_ACQUIRE)
    if (key >= CJTHREAD_KEYS_MAX || key >= cnt) { return 0u64 }
    return rawReadU64(cjt + CJT_OFF_LOCAL_DATA + UInt64(key) * 8u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cleanCJThreadKeys(cjt: UInt64): Unit {
    let keysBase = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysAbi).toUIntNative() })
    var iter: UInt32 = 0u32
    while (iter < CJTHREAD_DESTRUCTOR_ITERATIONS) {
        let cnt = memLdU32(u64ToU32Ptr(keysBase), MEMORY_ORDER_ACQUIRE)
        var anyNonNull = false
        var i: UInt32 = 0u32
        while (i < cnt && i < CJTHREAD_KEYS_MAX) {
            let slot = cjt + CJT_OFF_LOCAL_DATA + UInt64(i) * 8u64
            let v = rawReadU64(slot)
            if (v != 0u64) {
                anyNonNull = true
                // Clear the slot before invoking the destructor.
                rawWriteU64(slot, 0u64)
                let dtor = memLdU64(u64ToU64Ptr(keysBase + (UInt64(i) + 1u64) * 8u64), MEMORY_ORDER_ACQUIRE)
                if (dtor != 0u64) {
                    let _ = asmCallFn3(dtor, v, 0u64, 0u64)
                }
            }
            i = i + 1u32
        }
        if (!anyNonNull) { break }
        iter = iter + 1u32
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCleanCurrentKeys(): Unit {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) {
        cleanCJThreadKeys(cjt)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveKeysReset(): Unit {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysLock).toUIntNative() })
    let keysBase = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysAbi).toUIntNative() })
    spinLockAddr(lockAddr)
    rawMemZero(keysBase, 80u64)
    spinUnlockAddr(lockAddr)
}

// Exact 14-word (112-byte) LP64 `ThreadLocalData` layout (`Mutator/ThreadLocal.cpp:320-369`).
@C
public struct ThreadLocalDataAbi {
    public var buffer: UInt64 = 0u64                 // +0  (0 * 8)
    public var mutator: UInt64 = 0u64                // +8  (1 * 8)
    public var cjthread: UInt64 = 0u64               // +16 (2 * 8)
    public var schedule: UInt64 = 0u64               // +24 (3 * 8)
    public var preemptFlag: UInt64 = 0u64            // +32 (4 * 8)
    public var protectAddr: UInt64 = 0u64            // +40 (5 * 8)
    public var pollingWord: UInt64 = 0u64            // +48 (6 * 8)
    public var tid: UInt64 = 0u64                    // +56 (7 * 8)
    public var foreignCJThread: UInt64 = 0u64        // +64 (8 * 8)
    public var interpreterCJThreadData: UInt64 = 0u64 // +72 (9 * 8)
    public var reserved0: UInt64 = 0u64              // +80 (10 * 8)
    public var reserved1: UInt64 = 0u64              // +88 (11 * 8)
    public var gcData: UInt64 = 0u64                 // +96 (12 * 8)
    public var reserved2: UInt64 = 0u64              // +104 (13 * 8) -> total 112 bytes
}

public const TLD_OFF_BUFFER: UInt64 = 0u64
public const TLD_OFF_MUTATOR: UInt64 = 8u64
public const TLD_OFF_CJTHREAD: UInt64 = 16u64
public const TLD_OFF_SCHEDULE: UInt64 = 24u64
public const TLD_OFF_PREEMPT_FLAG: UInt64 = 32u64
public const TLD_OFF_PROTECT_ADDR: UInt64 = 40u64
public const TLD_OFF_POLLING_WORD: UInt64 = 48u64
public const TLD_OFF_TID: UInt64 = 56u64
public const TLD_OFF_FOREIGN_CJT: UInt64 = 64u64
public const TLD_OFF_INTERP_DATA: UInt64 = 72u64
public const TLD_OFF_GC_DATA: UInt64 = 96u64
public const TLD_TOTAL_BYTES: UInt64 = 112u64

// Per-OS-thread fallback table for `threadObject` & `coErrno` when running outside a CJThread
// (2048 slots * 24 bytes = 49152 bytes anon slab: tid@0, threadObj@8, coErrno@16)
public const FALLBACK_TLS_MAX: UInt64 = 2048u64
public const FALLBACK_TLS_SLOT_BYTES: UInt64 = 24u64
const FALLBACK_TLS_SLAB_BYTES: UInt64 = (FALLBACK_TLS_MAX * FALLBACK_TLS_SLOT_BYTES + 4095u64) & (!4095u64)
public const FALLBACK_TLS_OFF_TID: UInt64 = 0u64
public const FALLBACK_TLS_OFF_OBJ: UInt64 = 8u64
public const FALLBACK_TLS_OFF_ERRNO: UInt64 = 16u64

public var g_fallbackTlsSlab: UInt64 = 0u64
public var g_fallbackTlsLock: UInt32 = 0u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureFallbackTlsSlot(): UInt64 {
    var slab = memLdU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, MEMORY_ORDER_ACQUIRE)
    if (slab == 0u64) {
        let candidate = vmemCommitAnon(FALLBACK_TLS_SLAB_BYTES)
        if (candidate == 0u64) { return 0u64 }
        rawMemZero(candidate, FALLBACK_TLS_SLAB_BYTES)
        let prev = memCasU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, 0u64, candidate)
        if (prev == 0u64) {
            slab = candidate
        } else {
            let _ = vmemRelease(candidate, FALLBACK_TLS_SLAB_BYTES)
            slab = prev
        }
    }
    let tid = UInt64(Int64(sysGetTid()))
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_fallbackTlsLock).toUIntNative() })
    spinLockAddr(lockAddr)
    var freeSlot: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < FALLBACK_TLS_MAX) {
        let slot = slab + i * FALLBACK_TLS_SLOT_BYTES
        let slotTid = rawReadU64(slot + FALLBACK_TLS_OFF_TID)
        if (slotTid == tid) {
            spinUnlockAddr(lockAddr)
            return slot
        }
        if (slotTid == 0u64 && freeSlot == 0u64) {
            freeSlot = slot
        }
        i = i + 1u64
    }
    if (freeSlot != 0u64) {
        memStU64(u64ToU64Ptr(freeSlot + FALLBACK_TLS_OFF_OBJ), 0u64, MEMORY_ORDER_RELEASE)
        rawWriteU64(freeSlot + FALLBACK_TLS_OFF_ERRNO, 0u64)
        memStU64(u64ToU64Ptr(freeSlot + FALLBACK_TLS_OFF_TID), tid, MEMORY_ORDER_RELEASE)
    }
    spinUnlockAddr(lockAddr)
    return freeSlot
}

// Reclaims the calling OS thread's fallback TLS slot on thread detach/exit.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveReleaseFallbackTlsSlot(): Unit {
    let slab = memLdU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, MEMORY_ORDER_ACQUIRE)
    if (slab == 0u64) { return }
    let tid = UInt64(Int64(sysGetTid()))
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_fallbackTlsLock).toUIntNative() })
    spinLockAddr(lockAddr)
    var i: UInt64 = 0u64
    while (i < FALLBACK_TLS_MAX) {
        let slot = slab + i * FALLBACK_TLS_SLOT_BYTES
        if (rawReadU64(slot + FALLBACK_TLS_OFF_TID) == tid) {
            memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), 0u64, MEMORY_ORDER_RELEASE)
            rawWriteU64(slot + FALLBACK_TLS_OFF_ERRNO, 0u64)
            memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_TID), 0u64, MEMORY_ORDER_RELEASE)
            break
        }
        i = i + 1u64
    }
    spinUnlockAddr(lockAddr)
}

// Per-CJThread `coErrno` Accessors (for `rt_net` / `CJ_SockErrnoGet`/`Set`)

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadErrnoSet(err: Int32): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) {
        rawWriteU32(cjt + CJT_OFF_CO_ERRNO, UInt32(err))
        return 0u64
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        rawWriteU32(slot + FALLBACK_TLS_OFF_ERRNO, UInt32(err))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadErrnoGet(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) {
        return Int32(rawReadU32(cjt + CJT_OFF_CO_ERRNO))
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        return Int32(rawReadU32(slot + FALLBACK_TLS_OFF_ERRNO))
    }
    return 0i32
}

// `ThreadLocalData` ABI Offset Check (`CJ_MCC_CheckThreadLocalDataOffset`)

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveVerifyThreadLocalDataLayout(): Bool {
    var probe = ThreadLocalDataAbi()
    let base = UInt64(unsafe { CPointer<UInt8>(inout probe).toUIntNative() })
    let offBuf = UInt64(unsafe { CPointer<UInt8>(inout probe.buffer).toUIntNative() }) - base
    let offMut = UInt64(unsafe { CPointer<UInt8>(inout probe.mutator).toUIntNative() }) - base
    let offCjt = UInt64(unsafe { CPointer<UInt8>(inout probe.cjthread).toUIntNative() }) - base
    let offSch = UInt64(unsafe { CPointer<UInt8>(inout probe.schedule).toUIntNative() }) - base
    let offPre = UInt64(unsafe { CPointer<UInt8>(inout probe.preemptFlag).toUIntNative() }) - base
    let offPro = UInt64(unsafe { CPointer<UInt8>(inout probe.protectAddr).toUIntNative() }) - base
    let offPol = UInt64(unsafe { CPointer<UInt8>(inout probe.pollingWord).toUIntNative() }) - base
    let offTid = UInt64(unsafe { CPointer<UInt8>(inout probe.tid).toUIntNative() }) - base
    let offFor = UInt64(unsafe { CPointer<UInt8>(inout probe.foreignCJThread).toUIntNative() }) - base
    let offInt = UInt64(unsafe { CPointer<UInt8>(inout probe.interpreterCJThreadData).toUIntNative() }) - base
    let offGc = UInt64(unsafe { CPointer<UInt8>(inout probe.gcData).toUIntNative() }) - base
    return offBuf == TLD_OFF_BUFFER &&
        offMut == TLD_OFF_MUTATOR &&
        offCjt == TLD_OFF_CJTHREAD &&
        offSch == TLD_OFF_SCHEDULE &&
        offPre == TLD_OFF_PREEMPT_FLAG &&
        offPro == TLD_OFF_PROTECT_ADDR &&
        offPol == TLD_OFF_POLLING_WORD &&
        offTid == TLD_OFF_TID &&
        offFor == TLD_OFF_FOREIGN_CJT &&
        offInt == TLD_OFF_INTERP_DATA &&
        offGc == TLD_OFF_GC_DATA
}

// `CJ_MCC_CheckThreadLocalDataOffset` / `MRT_CheckThreadLocalDataOffset` (`ThreadLocal.cpp:320-379`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCheckThreadLocalDataOffset(): UInt64 {
    return if (schedLiveVerifyThreadLocalDataLayout()) { 0u64 } else { 1u64 }
}

// A reused OS thread must present a fresh CJThread identity to Future
// and the inline mutex acquire. Keep these IDs outside the OS TID range.
var g_carrierTaskId = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCarrierId(): UInt64 {
    let tls = sysCarrierTls()
    if (tls != 0u64 && rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) == tls + CARRIER_SCHEDULE) {
        let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
        if (cjt != 0u64) { return rawReadU64(cjt + CJT_OFF_ID) }
    }
    return UInt64(Int64(sysCarrierTid()))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedAttachCarrier(tls: UInt64, cjt: UInt64, tid: UInt64): Unit {
    // schedule_impl.h: native socket operations consult processorNum and
    // freeNum at +24/+28. Each carrier has a single busy OS thread.
    let schedule = tls + CARRIER_SCHEDULE
    rawWriteU32(schedule, SCHD_STATE_RUNNING)
    rawWriteU32(schedule + 24u64, 1u32)
    rawWriteU32(schedule + 28u64, 0u32)
    rawWriteU32(schedule + 40u64, UInt32(SCHD_TYPE_FOREIGN))
    rawWriteU64(tls + UInt64(TLD_SCHEDULE_OFFSET), schedule)
    let id = if (tid == 0u64) {
        (1u64 << 32u64) + memAddU64(unsafe { CPointer<UInt64>(inout g_carrierTaskId) }, 1u64)
    } else { tid }
    rawWriteU64(cjt + CJT_OFF_ID, id)
    rawWriteU64(cjt + CJT_OFF_ARG_START, cjt + CJT_OFF_ARG_BUF)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    rawWriteU64(tls + UInt64(TLD_CJTHREAD_OFFSET), cjt)
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, 1u64)
}
