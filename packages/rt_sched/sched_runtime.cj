// Runtime configuration, initialization, task submission and teardown.

package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchAddU64 as memAddU64
}

public const SCHED_RT_E_OK: Int32 = 0i32
public const SCHED_RT_E_ARGS: Int32 = -1i32
public const SCHED_RT_E_TIMEOUT: Int32 = -2i32
public const SCHED_RT_E_STATE: Int32 = -3i32
public const SCHED_RT_E_FAILED: Int32 = -4i32

// `struct RuntimeConfigEntryV1` (16 bytes: key @ +0, value @ +8)
public const RT_CFG_V1_ENTRY_BYTES: UInt64 = 16u64
public const RT_CFG_V1_OFF_KEY: UInt64 = 0u64
public const RT_CFG_V1_OFF_VALUE: UInt64 = 8u64

// `struct RuntimeParam` (168 bytes on LP64, `Cangjie.h`)
const SCHED_RP_OFF_REGION_SIZE: UInt64 = 0u64
const SCHED_RP_OFF_HEAP_SIZE: UInt64 = 8u64
const SCHED_RP_OFF_TH_STACK_KB: UInt64 = 144u64
const SCHED_RP_OFF_CO_STACK_KB: UInt64 = 152u64
const SCHED_RP_OFF_PROC_NUM: UInt64 = 160u64

// Lifecycle state: 0 = uninitialized, 1 = initialized, 2 = finished
public var g_rtLifecycleState: UInt32 = 0u32
public var g_rtLifecycleLock: UInt32 = 0u32
public var g_rtMainThreadHandle: UInt64 = 0u64
public var g_rtConfigEntries: UInt64 = 0u64
public var g_rtConfigCount: UInt64 = 0u64
public var g_rtCoStackKB: UInt64 = 1024u64
public var g_rtThStackKB: UInt64 = 1024u64
public var g_rtProcNum: UInt32 = 1u32
public var g_rtStartExecCount: UInt64 = 0u64

// `size` counts the terminating NUL of `lit`. Stops at the first mismatch, so a shorter
// `cstr` is never read past its own NUL.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCStrEqLit(cstr: UInt64, lit: UInt64, size: UInt64): Bool {
    if (cstr == 0u64) { return false }
    var i: UInt64 = 0u64
    while (i < size) {
        if (rawReadU8(cstr + i) != rawReadU8(lit + i)) { return false }
        i = i + 1u64
    }
    return true
}

// Returns 0, which every caller rejects, when the value does not fit in 64 bits.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedParseDecimalU64(cstr: UInt64): UInt64 {
    if (cstr == 0u64) { return 0u64 }
    var v: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (true) {
        let ch = rawReadU8(cstr + i)
        if (ch < 48u8 || ch > 57u8) { break }
        let d = UInt64(ch - 48u8)
        if (v > (!0u64 - d) / 10u64) { return 0u64 }
        v = v * 10u64 + d
        i = i + 1u64
    }
    return v
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedApplyConfigV1(entries: UInt64, count: UInt64): Unit {
    g_rtConfigEntries = entries
    g_rtConfigCount = count
    if (entries == 0u64 || count == 0u64) { return }
    var i: UInt64 = 0u64
    let limit = if (count > 256u64) { 256u64 } else { count }
    var procNumKey: VArray<UInt8, $15> = [99u8, 106u8, 80u8, 114u8, 111u8, 99u8, 101u8, 115u8, 115u8, 111u8, 114u8, 78u8, 117u8, 109u8, 0u8] // "cjProcessorNum\0"
    var stackSizeKey: VArray<UInt8, $12> = [99u8, 106u8, 83u8, 116u8, 97u8, 99u8, 107u8, 83u8, 105u8, 122u8, 101u8, 0u8] // "cjStackSize\0"
    let procNumPtr = UInt64(unsafe { CPointer<UInt8>(inout procNumKey).toUIntNative() })
    let stackSizePtr = UInt64(unsafe { CPointer<UInt8>(inout stackSizeKey).toUIntNative() })
    while (i < limit) {
        let entry = entries + i * RT_CFG_V1_ENTRY_BYTES
        let key = rawReadU64(entry + RT_CFG_V1_OFF_KEY)
        let val = rawReadU64(entry + RT_CFG_V1_OFF_VALUE)
        if (key != 0u64 && val != 0u64) {
            if (schedCStrEqLit(key, procNumPtr, 15u64)) {
                let n = schedParseDecimalU64(val)
                if (n > 0u64 && n <= 1024u64) { g_rtProcNum = UInt32(n) }
            }
            // Value is in KB.
            if (schedCStrEqLit(key, stackSizePtr, 12u64)) {
                let kb = schedParseDecimalU64(val)
                if (kb >= 64u64 && kb <= 1048576u64) { g_rtCoStackKB = kb }
            }
        }
        i = i + 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsRuntimeInited(): Bool {
    return memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE) == 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsRuntimeFinished(): Bool {
    return memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE) == 2u32
}

// Pure-Cangjie `InitCJRuntime` (`CangjieRuntimeApi.cpp:167-310`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveInitCJRuntime(paramPtr: UInt64): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let st = memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE)
    if (st == 1u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    if (st == 2u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_STATE
    }
    var thStackKB = g_rtThStackKB
    var coStackKB = g_rtCoStackKB
    var procNum = g_rtProcNum
    if (paramPtr != 0u64) {
        let regKB = rawReadU64(paramPtr + SCHED_RP_OFF_REGION_SIZE)
        if (regKB != 0u64 && (regKB < 4u64 || regKB > 2048u64)) {
            spinUnlockAddr(lockAddr)
            return SCHED_RT_E_ARGS
        }
        let co = rawReadU64(paramPtr + SCHED_RP_OFF_CO_STACK_KB)
        if (co != 0u64) {
            if (co < 64u64 || co > 1048576u64) {
                spinUnlockAddr(lockAddr)
                return SCHED_RT_E_ARGS
            }
            coStackKB = co
        }
        let th = rawReadU64(paramPtr + SCHED_RP_OFF_TH_STACK_KB)
        if (th != 0u64) { thStackKB = th }
        let pn = rawReadU32(paramPtr + SCHED_RP_OFF_PROC_NUM)
        if (pn != 0u32) { procNum = pn }
    }
    if (procNum == 0u32) { procNum = 1u32 }
    g_rtThStackKB = thStackKB
    g_rtCoStackKB = coStackKB
    g_rtProcNum = procNum
    let _ = schedLiveSetActive(1u64)
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 1u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// Pure-Cangjie `FiniCJRuntime` (`CangjieRuntimeApi.cpp:371-415`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFiniCJRuntime(): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let st = memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE)
    if (st == 0u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_STATE
    }
    if (st == 2u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64) {
        let _ = schedLiveScheduleStopOutside(defSch)
    }
    let _ = schedLiveFreeCommandLineArgs()
    g_rtMainThreadHandle = 0u64
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 2u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// Reset helper for unit tests only (allows repeated init/fini cycles in one process).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveResetRuntimeStateForTest(): UInt64 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let _ = schedLiveFreeCommandLineArgs()
    g_rtMainThreadHandle = 0u64
    g_rtConfigEntries = 0u64
    g_rtConfigCount = 0u64
    g_rtCoStackKB = 1024u64
    g_rtThStackKB = 1024u64
    g_rtProcNum = 1u32
    g_rtStartExecCount = 0u64
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 0u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return 0u64
}

// `CJ_MRT_CjRuntimeInit` (`CjScheduler.cpp:725-734`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeInit(): UInt64 {
    g_rtConfigEntries = 0u64
    g_rtConfigCount = 0u64
    let _ = schedLiveInitCJRuntime(0u64)
    return 0u64
}

// `CJ_MRT_CjRuntimeInitWithConfigV1` (`CjScheduler.cpp:736-745`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeInitWithConfigV1(entries: UInt64, count: UInt64): UInt64 {
    schedApplyConfigV1(entries, count)
    let _ = schedLiveInitCJRuntime(0u64)
    return 0u64
}

// `CJ_MRT_CjRuntimeStart` (`CjScheduler.cpp:758-784`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeStart(execute: UInt64): UInt64 {
    if (!schedLiveIsRuntimeInited()) {
        let _ = schedLiveRuntimeInit()
    }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64 && execute != 0u64) {
        var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
        let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
        rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, execute)
        var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
        let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
        let _ = schedLiveCJThreadAttrInit(attrAddr)
        let _ = schedLiveCJThreadAttrStackSizeSet(attrAddr, UInt32(g_rtCoStackKB * 1024u64))
        let h = schedLiveCJThreadNew(defSch, attrAddr, execute, lwtAddr, UInt32(LWT_DATA_BYTES), 0u32, 0u64)
        g_rtMainThreadHandle = h
        let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_rtStartExecCount) }, 1u64)
        let _ = schedLiveScheduleStart()
        return h
    }
    // Standalone direct-invocation path (when no multi-carrier scheduler was constructed):
    // invokes the entry function cleanly and records execution.
    if (execute != 0u64) {
        let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_rtStartExecCount) }, 1u64)
        return asmCallFn3(execute, 0u64, 0u64, 0u64)
    }
    return 0u64
}

// `RunCJTaskToSchedule` (`CangjieRuntimeApi.cpp:560`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTaskToSchedule(fnPtr: UInt64, argPtr: UInt64, sch: UInt64): UInt64 {
    if (fnPtr == 0u64 || !schedLiveIsRuntimeInited()) { return 0u64 }
    let targetSch = if (sch != 0u64) { sch } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    return schedLiveCJThreadNew(targetSch, attrAddr, fnPtr, argPtr, 0u32, 0u32, 0u64)
}

// `RunCJTask` (`CangjieRuntimeApi.cpp:559`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTask(fnPtr: UInt64, argPtr: UInt64): UInt64 {
    return schedLiveRunCJTaskToSchedule(fnPtr, argPtr, g_schedManagerAbi.words[1])
}

// `RunCJTaskWithLocal` (`CangjieRuntimeApi.cpp:569`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTaskWithLocal(fnPtr: UInt64, argPtr: UInt64, dataPtr: UInt64, num: Int32): UInt64 {
    if (fnPtr == 0u64 || !schedLiveIsRuntimeInited()) { return 0u64 }
    if (num < 0i32 || UInt32(num) > CJTHREAD_KEYS_MAX) { return 0u64 }
    if (num > 0i32 && dataPtr == 0u64) { return 0u64 }
    let targetSch = g_schedManagerAbi.words[1]
    if (targetSch == 0u64) { return 0u64 }
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    if (num > 0i32) {
        if (schedLiveCJThreadAttrSpecificSet(attrAddr, UInt32(num), dataPtr) != 0i32) {
            return 0u64
        }
    }
    return schedLiveCJThreadNew(targetSch, attrAddr, fnPtr, argPtr, 0u32, 0u32, 0u64)
}

// `CJ_MRT_RuntimeNewSubScheduler` (`CjScheduler.cpp:924`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeNewSubScheduler(): UInt64 {
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(attrAddr, g_rtThStackKB, g_rtCoStackKB, 1u32, false, true)
    return schedLiveScheduleNew(SCHD_TYPE_FOREIGN, attrAddr)
}

// `CJ_MRT_StopSubScheduler` (`CjScheduler.cpp:890`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStopSubScheduler(sch: UInt64): Int8 {
    if (sch == 0u64) { return -1i8 }
    // The foreign owner tears down its own thread and schedule. Never
    // publish EXITING or post its semaphore from the sub-scheduler API.
    let kind = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (kind == SCHD_TYPE_FOREIGN) { return 0i8 }
    if (kind != SCHD_TYPE_UI) { return -1i8 }
    // Claim the join once, including when stop races startup.
    let state = u64ToU32Ptr(sch + SCH_OFF_STATE)
    let before = memLdU32(state, MEMORY_ORDER_ACQUIRE)
    if (before == SCHD_STATE_EXITING || before == SCHD_STATE_EXITED ||
        memCasU32(state, before, SCHD_STATE_EXITING) != before) { return -1i8 }
    let rc = schedLiveScheduleStopOutside(sch)
    return if (rc == 0i32) { 0i8 } else { -1i8 }
}
