// Foreign thread binding, exclusive execution and external coroutines.

package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicFetchAddU32 as memAddU32,
    atomicFetchSubU32 as memSubU32,
    atomicStoreU64 as memStU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRebindCJThread(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
    if (thr0 == 0u64) { return 0u64 }
    rawWriteU64(cjt + CJT_OFF_THREAD, thr0)
    rawWriteU64(thr0 + THR_OFF_CJTHREAD, cjt)
    tlsSetCJThread(cjt)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJForeignThreadExit(foreignCjt: UInt64): UInt64 {
    if (foreignCjt == 0u64) { return 0u64 }
    let sch = rawReadU64(foreignCjt + CJT_OFF_SCHEDULE)
    allCJThreadRemove(foreignCjt)
    cjthreadMemFree(foreignCjt)
    if (sch != 0u64) {
        let _ = schedLiveScheduleNonDefaultFree(sch)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveBindOSThread(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return -1i32 }
    let thr = curThread()
    if (thr == 0u64 || rawReadU64(cjt + CJT_OFF_BOUND_THR) != 0u64) { return -1i32 }
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, thr)
    rawWriteU64(thr + THR_OFF_BOUND_CJT, cjt)
    if (g_workerHook != 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS), 1u32)
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func unbindWorker(cjt: UInt64): Unit {
    let thr = rawReadU64(cjt + CJT_OFF_BOUND_THR)
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, 0u64)
    rawWriteU64(thr + THR_OFF_BOUND_CJT, 0u64)
    if (g_workerHook != 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS), 1u32)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveUnbindOSThread(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || rawReadU64(cjt + CJT_OFF_BOUND_THR) == 0u64) { return -1i32 }
    unbindWorker(cjt)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveCJThreadNew(fnPtr: UInt64, argStart: UInt64, argSize: UInt32, rootColor: UInt64): UInt64 {
    let callerSch = tlsGetSchedule()
    var sch = rtHook(SCHED_HOOK_CREATE_SUB_SCHED, UInt64(SCHD_TYPE_EXCLUSIVE), 0u64, 0u64, 0u64)
    if (sch == 0u64) {
        var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
        let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
        let _ = schedLiveScheduleAttrInitWithParams(attrAddr, 1024u64, 1024u64, 1u32, false, true)
        sch = schedLiveScheduleNew(SCHD_TYPE_EXCLUSIVE, attrAddr)
    }
    if (sch == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    let cjt = schedLiveCJThreadNewCore(sch, 0u64, fnPtr, argStart, argSize, rootColor, 0u64, 0u64, 0u64, 0u64)
    if (cjt == 0u64) {
        // Creating the schedule bound it to this thread; unbind it before the release.
        tlsSetSchedule(callerSch)
        let _ = schedLiveScheduleNonDefaultFree(sch)
    }
    return cjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsExclusiveCJThread(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    return sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_EXCLUSIVE
}

// Canonical `ExclusiveGetThreadContext(struct Thread* thread) -> &thread->context`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1376`, `ExclusiveScope.S:141`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveGetThreadContext(thread: UInt64): UInt64 {
    if (thread == 0u64) { return 0u64 }
    return thread + THR_OFF_CONTEXT
}

// Canonical `ExclusiveExecutor(struct Thread* thread, struct CJThread* newCJThread)`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1347`, `ExclusiveScope.S:163`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveExecutor(thread: UInt64, newCjt: UInt64): UInt64 {
    if (thread == 0u64 || newCjt == 0u64) { return 0u64 }
    let newSch = rawReadU64(newCjt + CJT_OFF_SCHEDULE)
    let flg = rawReadU32(newCjt + CJT_OFF_FLAGS)
    rawWriteU32(newCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
    memStU32(u64ToU32Ptr(newCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    rawWriteU64(thread + THR_OFF_CJTHREAD, newCjt)
    rawWriteU64(newCjt + CJT_OFF_THREAD, thread)
    if (newSch != 0u64) {
        let newProc = procAt(newSch, 0u64)
        rawWriteU64(thread + THR_OFF_PROCESSOR, newProc)
        if (newProc != 0u64) { memStU64(u64ToU64Ptr(newProc + PROC_OFF_THREAD), thread, MEMORY_ORDER_RELEASE) }
        tlsSetSchedule(newSch)
    }
    tlsSetCJThread(newCjt)
    tlsSetProtectAddr(0u64)
    let tls = schedGetTls()
    if (tls != 0u64) {
        let mutatorPtr = rawReadU64(newCjt + CJT_OFF_MUTATOR)
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
    }
    let fnPtr = rawReadU64(newCjt + CJT_OFF_FUNC)
    let arg = rawReadU64(newCjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(newCjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    return 0u64
}

// Canonical `ExclusiveRestore(oldCJThread, thread, newCJThread, oldProcessor)`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1394`, `ExclusiveScope.S:187`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveRestore(
    oldCjt: UInt64,
    thread: UInt64,
    newCjt: UInt64,
    oldProc: UInt64
): UInt64 {
    if (oldCjt == 0u64 || thread == 0u64 || newCjt == 0u64 || oldProc == 0u64) { return 0u64 }
    let oldSch = rawReadU64(oldCjt + CJT_OFF_SCHEDULE)
    let newSch = rawReadU64(newCjt + CJT_OFF_SCHEDULE)
    if (oldSch == 0u64 || newSch == 0u64) { return 0u64 }
    rawWriteU64(thread + THR_OFF_PROCESSOR, oldProc)
    memStU64(u64ToU64Ptr(oldProc + PROC_OFF_THREAD), thread, MEMORY_ORDER_RELEASE)
    tlsSetSchedule(oldSch)
    tlsSetCJThread(oldCjt)
    rawWriteU64(thread + THR_OFF_CJTHREAD, oldCjt)
    let tls = schedGetTls()
    if (tls != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR, tls, rawReadU64(oldCjt + CJT_OFF_MUTATOR), 0u64, 0u64)
    }
    tlsSetProtectAddr(rawReadU64(oldCjt + CJT_OFF_STK_GUARD))
    allCJThreadRemove(newCjt)
    schedFree(newCjt)
    let _ = schedLiveScheduleNonDefaultFree(newSch)
    return 0u64
}

// Lua/External Coroutine APIs (`CreateCJThread` / `Suspend` / `Resume` / `Destroy`)

// LuaCJThread layout (160B): cjt@0, func@8, arg@16, result@24, sem@32 (u32), state@36 (i32)
const LUA_OFF_CJT: UInt64 = 0u64
const LUA_OFF_FUNC: UInt64 = 8u64
const LUA_OFF_ARG: UInt64 = 16u64
const LUA_OFF_RES: UInt64 = 24u64
const LUA_OFF_SEM: UInt64 = 32u64
const LUA_OFF_STATE: UInt64 = 36u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampLuaWrap(argPtr: UInt64, argSz: UInt64): UInt64 {
    let _ = argSz
    let lua = rawReadU64(argPtr)
    let fnPtr = rawReadU64(lua + LUA_OFF_FUNC)
    let uarg = rawReadU64(lua + LUA_OFF_ARG)
    let res = asmCallFn3(fnPtr, uarg, 0u64, 0u64)
    rawWriteU64(lua + LUA_OFF_RES, res)
    memStU32(u64ToU32Ptr(lua + LUA_OFF_STATE), 2u32, MEMORY_ORDER_RELEASE) // finished
    futexSemPost(lua + LUA_OFF_SEM)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaCreate(fnPtr: UInt64, arg: UInt64, stackSize: UInt64): UInt64 {
    if (fnPtr == 0u64) { return 0u64 }
    let lua = schedCalloc(64u64)
    if (lua == 0u64) { return 0u64 }
    rawWriteU64(lua + LUA_OFF_FUNC, fnPtr)
    rawWriteU64(lua + LUA_OFF_ARG, arg)
    rawWriteU32(lua + LUA_OFF_SEM, 0u32)
    rawWriteU32(lua + LUA_OFF_STATE, 0u32) // suspended/created
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    if (stackSize > 0u64) {
        let _ = schedLiveCJThreadAttrStackSizeSet(attrAddr, UInt32(stackSize))
    }
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    var luaPtr: UInt64 = lua
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampLuaWrap
    let defSch = g_schedManagerAbi.words[1]
    let cjt = schedLiveCJThreadNewCore(
        defSch, attrAddr,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        UInt64(unsafe { CPointer<UInt8>(inout luaPtr).toUIntNative() }),
        8u32, 0u64, 0u64, 0u64, 0u64, 0u64
    )
    if (cjt == 0u64) {
        schedFree(lua)
        return 0u64
    }
    rawWriteU64(lua + LUA_OFF_CJT, cjt)
    return lua
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaResume(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    futexSemWait(lua + LUA_OFF_SEM)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaYield(): Int32 {
    return schedLiveResched()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaStateGet(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    return Int32(memLdU32(u64ToU32Ptr(lua + LUA_OFF_STATE), MEMORY_ORDER_ACQUIRE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaResultGet(lua: UInt64): UInt64 {
    if (lua == 0u64) { return 0u64 }
    return rawReadU64(lua + LUA_OFF_RES)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaDestroy(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    schedFree(lua)
    return 0i32
}
