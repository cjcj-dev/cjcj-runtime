// Comprehensive Single-Threaded & Multi-Threaded Test Suite for `rt_sync`
// (`CJMutex`, `CJFuture`, `CJMonitor`, `CJWaitQueue`, `CJMultiConditionMonitor`, `syncSleepNanos`)
// via the direct Cangjie ABI. Linux uses pthreads for independent Future waiters.

package rt_sync_test

import std.collection.ArrayList
import rt_asm.{
    asmSetSyncHookTable,
    asmSyncHookCall
}
import rt_sync.*
@When[os == "Linux"]
import rt_sched.schedSetVdsoClock
@When[os == "Linux"]
import rt_sys.{FUTEX_REQUEUE_PRIVATE, SYS_NR_FUTEX, sysSyscall6}
import rt_mem.{
    rawReadU64,
    rawWriteU64,
    atomicLoadU32,
    atomicStoreReleaseU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicFetchAddU64,
    MEMORY_ORDER_ACQUIRE
}
import rt_sys.{
    KernelTimespec,
    SYS_CLOCK_MONOTONIC,
    sysClockMonotonicNanos,
    sysMmap,
    sysMunmap,
    sysMprotect,
    sysNanosleep,
    sysSchedYield,
    VMEM_PROT_NONE,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS
}

var g_passed: Int64 = 0
var g_failed: Int64 = 0
type SyncHook3Fn = CFunc<(UInt64, UInt64, UInt64) -> UInt64>
var g_syncHookProbeAddr: UInt64 = 0u64

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_sync_test: ${name}")
    }
}

func checkEqU64(name: String, actual: UInt64, expected: UInt64): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_sync_test: ${name}: expected ${expected}, got ${actual}")
    }
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func testSyncHook3(arg0: UInt64, arg1: UInt64, arg2: UInt64): UInt64 {
    let probe = g_syncHookProbeAddr
    if (probe != 0u64) {
        rawWriteU64(probe, arg0)
        rawWriteU64(probe + 8u64, arg1)
        rawWriteU64(probe + 16u64, arg2)
    }
    return arg0 ^ (arg1 << 1) ^ (arg2 << 2)
}

func testAsmSyncHookCallArgumentPassing(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap sync hook probe page", r.isOk())
    if (!r.isOk()) {
        return
    }
    let page = r.valU64()
    let table = page + 64u64
    g_syncHookProbeAddr = page
    unsafe {
        CPointer<SyncHook3Fn>(CPointer<UInt8>() + Int64(table)).write(testSyncHook3)
    }
    asmSetSyncHookTable(table)

    let actual = asmSyncHookCall(0u64, 0x1111u64, 0x2222u64, 0x3333u64)
    let expected = 0x1111u64 ^ (0x2222u64 << 1) ^ (0x3333u64 << 2)
    checkEqU64("asmSyncHookCall returns test hook result", actual, expected)
    checkEqU64("asmSyncHookCall passes arg0 exactly", rawReadU64(page), 0x1111u64)
    checkEqU64("asmSyncHookCall passes arg1 exactly", rawReadU64(page + 8u64), 0x2222u64)
    checkEqU64("asmSyncHookCall passes arg2 exactly", rawReadU64(page + 16u64), 0x3333u64)

    asmSetSyncHookTable(0u64)
    g_syncHookProbeAddr = 0u64
    let _ = sysMunmap(page, 4096u64)
}

func testMutexReentrantAndContended(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap mutex page", r.isOk())
    let page = r.valU64()
    let mtx = page
    let counterAddr = page + 128u64

    let rc = syncMutexInit(mtx)
    check("MutexInit rc==0", rc == 0i32)
    check("initial CheckStatus == false", !syncMutexCheckStatus(mtx))
    check("TryLock succeeds", syncMutexTryLock(mtx))
    check("LOCKED bit == 4 (LLVM opt ABI)", (rawReadU64(mtx + CJ_MUTEX_OFF_STATE) & MUTEX_STATE_LOCKED) == 4u64)
    check("CheckStatus == true after TryLock", syncMutexCheckStatus(mtx))

    // Reentrant lock depth 3
    syncMutexLock(mtx)
    check("TryLock reentrant succeeds", syncMutexTryLock(mtx))
    checkEqU64("ownCount == 3", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 3u64)

    syncMutexUnlock(mtx)
    checkEqU64("ownCount == 2", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 2u64)
    check("still held at depth 2", syncMutexCheckStatus(mtx))

    syncMutexUnlock(mtx)
    syncMutexUnlock(mtx)
    checkEqU64("ownCount == 0", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 0u64)
    check("CheckStatus == false after full unlock", !syncMutexCheckStatus(mtx))

    // 6-thread contended increment stress: 6 * 2000 == 12000 exact!
    rawWriteU64(counterAddr, 0u64)
    let futs = ArrayList<Future<Unit>>()
    var t: Int64 = 0
    while (t < 6) {
        let f = spawn {
            var k: Int64 = 0
            while (k < 2000) {
                syncMutexLock(mtx)
                let cur = rawReadU64(counterAddr)
                rawWriteU64(counterAddr, cur + 1u64)
                syncMutexUnlock(mtx)
                k = k + 1
            }
        }
        futs.add(f)
        t = t + 1
    }
    for (f in futs) {
        f.get()
    }
    checkEqU64("6x2000 contended mutex counter == 12000", rawReadU64(counterAddr), 12000u64)
    check("mutex unlocked after stress", !syncMutexCheckStatus(mtx))

    let _ = sysMunmap(page, 4096u64)
}

@When[os == "Linux"]
@C
func fixedClock(id: Int32, ts: CPointer<KernelTimespec>): Int32 {
    if (id != SYS_CLOCK_MONOTONIC) { return -1i32 }
    unsafe { ts.write(KernelTimespec.fromNanos(12345678901u64)) }
    return 0i32
}

@When[os == "Linux"]
@C
func unavailableClock(_: Int32, _: CPointer<KernelTimespec>): Int32 { return -1i32 }

@When[os == "Linux"]
func testSyncClock(): Unit {
    let fixed: CFunc<(Int32, CPointer<KernelTimespec>) -> Int32> = fixedClock
    let failed: CFunc<(Int32, CPointer<KernelTimespec>) -> Int32> = unavailableClock
    let _ = schedSetVdsoClock(UInt64(CPointer<Unit>(fixed).toUIntNative()))
    let now = syncMonotonicNanos()
    let _ = schedSetVdsoClock(UInt64(CPointer<Unit>(failed).toUIntNative()))
    var ts = KernelTimespec()
    let ptr = unsafe { CPointer<KernelTimespec>(inout ts) }
    let before = sysClockMonotonicNanos(ptr)
    let fallback = syncMonotonicNanos()
    let after = sysClockMonotonicNanos(ptr)
    let _ = schedSetVdsoClock(0u64)
    checkEqU64("sync deadlines use the scheduler clock", now, 12345678901u64)
    check("sync clock failure falls back to monotonic time", before > 0u64 && before <= fallback && fallback <= after)
}

// A timeout can also observe COMPLETE. Count only returns before the deadline.
func timedFutureWait(fut: UInt64): Bool {
    let start = syncMonotonicNanos()
    syncFutureWait(fut, 5_000_000_000)
    return syncMonotonicNanos() - start < 5_000_000_000u64 && syncFutureIsComplete(fut)
}

@When[os == "Linux"]
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@When[os == "Linux"]
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

@When[os == "Linux"]
@C
func timedFutureThread(fut: UInt64): UInt64 {
    let woke = timedFutureWait(fut)
    syncReleaseCarrier()
    return if (woke) { 1u64 } else { 0u64 }
}

@When[os == "Linux"]
func requeueFutureWaiters(from: UInt64, to: UInt64): Int64 {
    return sysSyscall6(SYS_NR_FUTEX, Int64(from), Int64(FUTEX_REQUEUE_PRIVATE), 0, 3, Int64(to), 0).raw
}

@When[os == "Linux"]
func testFutureBroadcast(fut: UInt64, node: UInt64): Unit {
    // The standalone sync instance blocks OS threads, including the only worker
    // when cjProcessorNum=1. Keep all three waiters outside that pool.
    var threads = VArray<UInt64, $3>(repeat: 0u64)
    var started = 0i64
    while (started < 3) {
        let rc = unsafe { pthread_create(CPointer<UInt64>(inout threads) + started, 0u64, timedFutureThread, fut) }
        if (rc != 0) { break }
        started++
    }

    // A busy pin precedes the kernel wait. Move sleepers without waking them
    // and require all three back on the generation word in a single snapshot.
    let word = node + SYNC_NODE_OFF_FUTEX
    let scratch = fut + CJ_FUTURE_MIN_BYTES
    let readyBy = syncMonotonicNanos() + 2_000_000_000u64
    var parked = 0i64
    while (started == 3 && syncMonotonicNanos() < readyBy) {
        if (requeueFutureWaiters(word, scratch) < 0) { break }
        parked = requeueFutureWaiters(scratch, word)
        if (parked == 3 || parked < 0) { break }
        sysSchedYield()
    }
    syncFutureNotifyAll(fut)
    check("three concurrent future waiters (started=${started}, parked=${parked})", parked == 3)
    for (i in 0..started) {
        var woke = 0u64
        let rc = unsafe { pthread_join(threads[i], CPointer<UInt64>(inout woke)) }
        if (rc != 0) { throw Exception("pthread_join failed: ${rc}") }
        check("future waiter notified before timeout", woke == 1u64)
    }
}

@When[os != "Linux"]
func testFutureBroadcast(fut: UInt64, node: UInt64): Unit {
    let waiters = ArrayList<Future<Bool>>()
    for (_ in 0..3) {
        waiters.add(spawn { timedFutureWait(fut) })
    }
    let readyBy = syncMonotonicNanos() + 2_000_000_000u64
    while (syncNodeBusyCount(node) != 3u32 && syncMonotonicNanos() < readyBy) {
        sysSchedYield()
    }
    check("three concurrent future waiters", syncNodeBusyCount(node) == 3u32)
    syncFutureNotifyAll(fut)
    for (w in waiters) {
        check("future waiter notified before timeout", w.get())
    }
}

func testFutureTimeoutAndNotifyAll(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap future page", r.isOk())
    let fut = r.valU64()

    syncFutureInit(fut)
    check("FutureIsComplete initial == false", !syncFutureIsComplete(fut))

    // Short timed wait (10ms) must return promptly without hanging
    let t0 = syncMonotonicNanos()
    syncFutureWait(fut, 10_000_000)
    let elapsed = syncMonotonicNanos() - t0
    check("FutureWait(10ms) timed out cleanly", !syncFutureIsComplete(fut))
    check("FutureWait(10ms) waited >= 5ms", elapsed >= 5_000_000u64)

    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(fut + CJ_FUTURE_OFF_WAIT_NATIVE))
    testFutureBroadcast(fut, node)
    check("FutureIsComplete == true after NotifyAll", syncFutureIsComplete(fut))
    syncNodeFree(node)
    let _ = sysMunmap(fut, 4096u64)
}

func testMonitorAndMultiCondition(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap monitor page", r.isOk())
    let page = r.valU64()
    let mtx = page
    let mon = page + 128u64
    let mcm = page + 256u64
    let wqA = page + 384u64
    let wqB = page + 512u64
    let flagAddr = page + 640u64

    let _ = syncMutexInit(mtx)
    rawWriteU64(mon + CJ_MONITOR_OFF_MUTEX_PTR, mtx)
    check("WaitQueueForMonitorInit == 0", syncWaitQueueForMonitorInit(mon) == 0i32)

    // Timed wait with reentrant lock depth 2 must return false & preserve ownCount==2
    syncMutexLock(mtx)
    syncMutexLock(mtx)
    let wRes = syncMonitorWait(mon, 10_000_000)
    check("MonitorWait timed out -> false", !wRes)
    checkEqU64("ownCount preserved == 2 after MonitorWait", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 2u64)
    syncMutexUnlock(mtx)
    syncMutexUnlock(mtx)

    // Producer-consumer handoff via MonitorWait + MonitorNotify
    rawWriteU64(flagAddr, 0u64)
    let consumer = spawn {
        syncMutexLock(mtx)
        while (rawReadU64(flagAddr) == 0u64) {
            let _ = syncMonitorWait(mon, 5_000_000_000)
        }
        let v = rawReadU64(flagAddr)
        syncMutexUnlock(mtx)
        return v
    }
    syncSleepNanos(15_000_000)
    syncMutexLock(mtx)
    rawWriteU64(flagAddr, 777u64)
    syncMonitorNotify(mon)
    syncMutexUnlock(mtx)
    checkEqU64("MonitorNotify delivered payload 777", consumer.get(), 777u64)

    // MultiConditionMonitor: two independent wait queues (wqA vs wqB)
    rawWriteU64(mcm + CJ_MCM_OFF_MUTEX_PTR, mtx)
    check("WaitQueueInit A == 0", syncWaitQueueInit(wqA) == 0i32)
    check("WaitQueueInit B == 0", syncWaitQueueInit(wqB) == 0i32)
    let flagA = page + 768u64
    let flagB = page + 800u64
    rawWriteU64(flagA, 0u64)
    rawWriteU64(flagB, 0u64)

    let waiterA = spawn {
        syncMutexLock(mtx)
        while (rawReadU64(flagA) == 0u64) {
            let _ = syncMultiConditionMonitorWait(mcm, wqA, 5_000_000_000)
        }
        let v = rawReadU64(flagA)
        syncMutexUnlock(mtx)
        return v
    }
    let waiterB = spawn {
        syncMutexLock(mtx)
        let woke = syncMultiConditionMonitorWait(mcm, wqB, 40_000_000)
        let v = if (woke) { rawReadU64(flagB) } else { 999u64 }
        syncMutexUnlock(mtx)
        return v
    }
    syncSleepNanos(10_000_000)
    // Notify ONLY wqA; wqB must NOT be woken and must time out -> 999
    syncMutexLock(mtx)
    rawWriteU64(flagA, 123u64)
    syncMultiConditionMonitorNotifyAll(mcm, wqA)
    syncMutexUnlock(mtx)
    checkEqU64("MultiCondition wqA woken -> 123", waiterA.get(), 123u64)
    checkEqU64("MultiCondition wqB NOT woken by wqA -> 999", waiterB.get(), 999u64)

    let _ = sysMunmap(page, 4096u64)
}

// ---------------------------------------------------------------------------
// Saferegion & Moving-GC Concurrency Helpers
// ---------------------------------------------------------------------------

// Raw kernel sleep for the GC coordinator thread (NEVER calls `syncLeaveSaferegion`,
// so the coordinator can safely nap while holding `syncGcPauseBegin()`).
func gcCoordNapNanos(scratchPage: UInt64, nanos: Int64): Unit {
    let ns = UInt64(nanos)
    rawWriteU64(scratchPage, ns / 1000000000u64)
    rawWriteU64(scratchPage + 8u64, ns % 1000000000u64)
    let reqPtr = syncAddrToTsPtr(scratchPage)
    let remPtr = syncAddrToTsPtr(scratchPage + 16u64)
    let _ = sysNanosleep(reqPtr, remPtr)
}

func copyBytesU64(dst: UInt64, src: UInt64, nBytes: UInt64): Unit {
    var off = 0u64
    while (off < nBytes) {
        rawWriteU64(dst + off, rawReadU64(src + off))
        off = off + 8u64
    }
}

func waitUntilWorkerInSaferegion(tidSlotAddr: UInt64, scratchPage: UInt64, maxIters: Int64): UInt64 {
    var i: Int64 = 0
    while (i < maxIters) {
        let tid = atomicLoadAcquireU64(syncAddrToU64Ptr(tidSlotAddr))
        if (tid != 0u64 && syncIsThreadInSaferegion(tid)) {
            return tid
        }
        gcCoordNapNanos(scratchPage, 200_000) // 0.2ms
        i = i + 1
    }
    return 0u64
}

// Pluggable `@C` `@NoHeapAlloc` hook callbacks for `testSaferegionHooksAndHandshakeMirror`.
// Hook ctx layout on off-heap page:
//   +0  enterCalls   : UInt64
//   +8  leaveCalls   : UInt64
//   +16 resolveCalls : UInt64
//   +24 lastEnterTid : UInt64
//   +32 lastLeaveTok : UInt64
const HOOK_CTX_OFF_ENTERS: UInt64 = 0u64
const HOOK_CTX_OFF_LEAVES: UInt64 = 8u64
const HOOK_CTX_OFF_RESOLVES: UInt64 = 16u64
const HOOK_CTX_OFF_LAST_TID: UInt64 = 24u64
const HOOK_CTX_OFF_LAST_TOK: UInt64 = 32u64
const TEST_COLOR_TAG_MASK: UInt64 = 0x0003_0000_0000_0000u64
const TEST_ADDR_UNCOLOR_MASK: UInt64 = 0x0000_FFFF_FFFF_FFFFu64

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func testSrEnterHook(tid: UInt64, ctx: UInt64): UInt64 {
    if (ctx != 0u64) {
        let _ = atomicFetchAddU64(syncAddrToU64Ptr(ctx + HOOK_CTX_OFF_ENTERS), 1u64)
        atomicStoreReleaseU64(syncAddrToU64Ptr(ctx + HOOK_CTX_OFF_LAST_TID), tid)
    }
    return tid ^ 0xA5A5_5A5A_1234_5678u64
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func testSrLeaveHook(hookToken: UInt64, ctx: UInt64): UInt64 {
    if (ctx != 0u64) {
        let _ = atomicFetchAddU64(syncAddrToU64Ptr(ctx + HOOK_CTX_OFF_LEAVES), 1u64)
        atomicStoreReleaseU64(syncAddrToU64Ptr(ctx + HOOK_CTX_OFF_LAST_TOK), hookToken)
    }
    return 0u64
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func testSrResolveHook(handleSlotAddr: UInt64, ctx: UInt64): UInt64 {
    if (ctx != 0u64) {
        let _ = atomicFetchAddU64(syncAddrToU64Ptr(ctx + HOOK_CTX_OFF_RESOLVES), 1u64)
    }
    if (handleSlotAddr == 0u64) {
        return 0u64
    }
    let raw = atomicLoadAcquireU64(syncAddrToU64Ptr(handleSlotAddr))
    return raw & TEST_ADDR_UNCOLOR_MASK
}

func testSaferegionNestedAndGcPauseGate(): Unit {
    check("initially not in saferegion", !syncIsCurrentThreadInSaferegion())
    let before = syncSaferegionTotalEnters()
    let t1 = syncEnterSaferegion()
    check("outer enter returns non-zero token", (t1 & 1u64) == 1u64)
    check("in saferegion after outer enter", syncIsCurrentThreadInSaferegion())
    let t2 = syncEnterSaferegion()
    check("nested enter returns 0 (outer owns exit)", t2 == 0u64)
    check("still in saferegion after nested enter", syncIsCurrentThreadInSaferegion())
    syncLeaveSaferegion(t2)
    check("still in saferegion after nested leave", syncIsCurrentThreadInSaferegion())
    syncLeaveSaferegion(t1)
    check("left saferegion after outer leave", !syncIsCurrentThreadInSaferegion())
    check("activeInSafe == 0 when idle", syncSaferegionActiveCount() == 0u32)
    check("totalEnters == totalLeaves when idle", syncSaferegionTotalEnters() == syncSaferegionTotalLeaves())

    // A native exit can retire the slot without a matching leave.
    let _ = syncEnterSaferegion()
    let _ = syncEnterSaferegion()
    syncReleaseCarrier()
    check("retiring a nested carrier balances the outer entry", syncSaferegionActiveCount() == 0u32)
    checkEqU64("lifetime entries include retired carriers", syncSaferegionTotalEnters(), before + 2u64)
    checkEqU64("retirement balances lifetime leaves", syncSaferegionTotalLeaves(), before + 2u64)
    let fresh = syncEnterSaferegion()
    check("reclaimed slot starts at depth zero", fresh != 0u64)
    check("per-thread counts restart on reuse", syncThreadSaferegionEnters(syncCurrentTid()) == 1u32)
    // The C2N assembly stub only preserves the low byte of the token.
    syncLeaveSaferegion(fresh & 255u64)
    check("reclaimed slot resumes", !syncIsCurrentThreadInSaferegion())
    checkEqU64("byte token closes one entry", syncSaferegionTotalLeaves(), before + 3u64)
}

// Force a woken waiter to lose the race once, without depending on how
// quickly the OS schedules it. The synthetic pause holds it at the exit gate.
func testMutexStarvationHandoff(): Unit {
    let page = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("map handoff page", page.isOk())
    if (page.isErr()) { return }
    let mutex = page.valU64()
    let state = syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_STATE)
    let tidSlot = mutex + 64u64
    let scratch = mutex + 128u64
    let _ = syncMutexInit(mutex)
    syncMutexLock(mutex)
    let waiter = spawn {
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot), syncCurrentTid())
        syncMutexLockCount(mutex, 2u64)
        let depth = rawReadU64(mutex + CJ_MUTEX_OFF_OWN_COUNT)
        syncMutexUnlockCount(mutex, 2u64)
        depth
    }
    check("waiter parked before handoff", waitUntilWorkerInSaferegion(tidSlot, scratch, 5000) != 0u64)
    let _ = syncGcPauseBegin()
    syncMutexUnlock(mutex)
    checkEqU64("unlock reserves exactly one spinner", atomicLoadAcquireU64(state), MUTEX_STATE_SPINNING)
    let barged = syncMutexTryLock(mutex)
    check("normal mode allows barging", barged)
    gcCoordNapNanos(scratch, 5_000_000)
    syncGcPauseEnd()
    if (barged) {
        var tries = 0
        while ((atomicLoadAcquireU64(state) & MUTEX_STATE_STARVING) == 0u64 && tries < 5000) {
            gcCoordNapNanos(scratch, 200_000)
            tries++
        }
        checkEqU64("starved spinner requeues", atomicLoadAcquireU64(state),
            MUTEX_STATE_STARVING | MUTEX_STATE_LOCKED | MUTEX_STATE_WAITER_UNIT)
        // Wait for the second park before gating the direct handoff.
        check("waiter parked again", waitUntilWorkerInSaferegion(tidSlot, scratch, 5000) != 0u64)
        let _ = syncGcPauseBegin()
        syncMutexUnlock(mutex)
        checkEqU64("handoff retains waiter", atomicLoadAcquireU64(state),
            MUTEX_STATE_STARVING | MUTEX_STATE_WAITER_UNIT)
        check("starvation blocks barging", !syncMutexTryLock(mutex))
        syncGcPauseEnd()
    }
    checkEqU64("handoff restores recursion", waiter.get(), 2u64)
    checkEqU64("last handoff drains all flags", atomicLoadAcquireU64(state), 0u64)
    syncNodeFree(rawReadU64(mutex + CJ_MUTEX_OFF_WAIT_NATIVE))
    let _ = sysMunmap(mutex, 4096u64)
}

// Proves that threads blocked in `syncSleepNanosSaferegion`, `syncMutexLockSlowCount`,
// `syncFutureWait`, and `syncMonitorWait`:
//   1. Transition into saferegion (`syncIsThreadInSaferegion(tid) == true`) while parked;
//   2. Stay gated inside `syncLeaveSaferegion` when woken during an active `syncGcPauseBegin`
//      window (NEVER touching post-wait managed state while GC STW pause is active);
//   3. Leave saferegion (`false`) and finish cleanly once `syncGcPauseEnd` releases the gate.
func testSaferegionLiveBlockingAllFourPrimitives(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap saferegion test page", r.isOk())
    let page = r.valU64()
    let scratch = page + 2048u64

    // (1) `syncSleepNanosSaferegion` / `syncSleepNanos`
    let tidSlot1 = page + 0u64
    let afterFlag1 = page + 8u64
    atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot1), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag1), 0u64)
    let wSleep = spawn {
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot1), syncCurrentTid())
        syncSleepNanosSaferegion(30_000_000) // 30ms
        atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag1), 1u64)
    }
    let sleepTid = waitUntilWorkerInSaferegion(tidSlot1, scratch, 5000)
    check("sleep worker observed in saferegion", sleepTid != 0u64)
    check("sleep worker activeInSafe >= 1", syncSaferegionActiveCount() >= 1u32)
    let _ = syncGcPauseBegin()
    // Nap 50ms > 30ms sleep: worker finishes nanosleep but MUST remain gated inside leave!
    gcCoordNapNanos(scratch, 50_000_000)
    check("sleep worker gated during GC pause (no post-wait access)",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag1)) == 0u64)
    check("sleep worker still reports in saferegion while gated", syncIsThreadInSaferegion(sleepTid))
    syncGcPauseEnd()
    wSleep.get()
    check("sleep worker completed after GC pause end",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag1)) == 1u64)
    check("sleep worker left saferegion", !syncIsThreadInSaferegion(sleepTid))
    check("sleep worker enters == leaves",
        syncThreadSaferegionEnters(sleepTid) == syncThreadSaferegionLeaves(sleepTid))

    // (2) `syncMutexLockSlowCount`
    let mtx = page + 128u64
    let tidSlot2 = page + 16u64
    let afterFlag2 = page + 24u64
    let _ = syncMutexInit(mtx)
    syncMutexLock(mtx)
    atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot2), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag2), 0u64)
    let wMtx = spawn {
        let myTid = syncCurrentTid()
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot2), myTid)
        syncMutexLockSlowCount(mtx, 1u64, myTid)
        atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag2), 1u64)
        syncMutexUnlock(mtx)
    }
    let mtxTid = waitUntilWorkerInSaferegion(tidSlot2, scratch, 5000)
    check("mutex waiter observed in saferegion", mtxTid != 0u64)
    let mtxNode = atomicLoadAcquireU64(syncAddrToU64Ptr(mtx + CJ_MUTEX_OFF_WAIT_NATIVE))
    check("mutex waitNode pinned busy==1 while parked", syncNodeBusyCount(mtxNode) == 1u32)
    let _ = syncGcPauseBegin()
    // Unlock mutex while GC pause is active -> futex wakes waiter, but leave gate holds it!
    syncMutexUnlock(mtx)
    gcCoordNapNanos(scratch, 15_000_000)
    check("mutex waiter gated during GC pause (no managed access)",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag2)) == 0u64)
    check("mutex waiter still in saferegion while gated", syncIsThreadInSaferegion(mtxTid))
    syncGcPauseEnd()
    wMtx.get()
    check("mutex waiter acquired & completed after GC pause end",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag2)) == 1u64)
    check("mutex waiter left saferegion", !syncIsThreadInSaferegion(mtxTid))
    check("mutex waitNode busy==0 after wakeup", syncNodeBusyCount(mtxNode) == 0u32)

    // (3) `syncFutureWait`
    let fut = page + 256u64
    let tidSlot3 = page + 32u64
    let afterFlag3 = page + 40u64
    syncFutureInit(fut)
    atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot3), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag3), 0u64)
    let wFut = spawn {
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot3), syncCurrentTid())
        syncFutureWait(fut, 5_000_000_000)
        atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag3), 1u64)
    }
    let futTid = waitUntilWorkerInSaferegion(tidSlot3, scratch, 5000)
    check("future waiter observed in saferegion", futTid != 0u64)
    let futNode = atomicLoadAcquireU64(syncAddrToU64Ptr(fut + CJ_FUTURE_OFF_WAIT_NATIVE))
    check("future waitNode pinned busy==1 while parked", syncNodeBusyCount(futNode) == 1u32)
    let _ = syncGcPauseBegin()
    syncFutureNotifyAll(fut)
    gcCoordNapNanos(scratch, 15_000_000)
    check("future waiter gated during GC pause",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag3)) == 0u64)
    check("future waiter still in saferegion while gated", syncIsThreadInSaferegion(futTid))
    syncGcPauseEnd()
    wFut.get()
    check("future waiter completed after GC pause end",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag3)) == 1u64)
    check("future waiter left saferegion", !syncIsThreadInSaferegion(futTid))
    check("future waitNode busy==0 after wakeup", syncNodeBusyCount(futNode) == 0u32)

    // (4) `syncMonitorWait`
    let monMtx = page + 384u64
    let mon = page + 512u64
    let tidSlot4 = page + 48u64
    let afterFlag4 = page + 56u64
    let _ = syncMutexInit(monMtx)
    rawWriteU64(mon + CJ_MONITOR_OFF_MUTEX_PTR, monMtx)
    let _ = syncWaitQueueForMonitorInit(mon)
    atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot4), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag4), 0u64)
    let wMon = spawn {
        syncMutexLock(monMtx)
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot4), syncCurrentTid())
        let woke = syncMonitorWait(mon, 5_000_000_000)
        if (woke) {
            atomicStoreReleaseU64(syncAddrToU64Ptr(afterFlag4), 1u64)
        }
        syncMutexUnlock(monMtx)
    }
    let monTid = waitUntilWorkerInSaferegion(tidSlot4, scratch, 5000)
    check("monitor waiter observed in saferegion", monTid != 0u64)
    let monNode = atomicLoadAcquireU64(syncAddrToU64Ptr(mon + CJ_MONITOR_OFF_WAIT_NATIVE))
    check("monitor waitNode pinned busy==1 while parked", syncNodeBusyCount(monNode) == 1u32)
    syncMutexLock(monMtx)
    let _ = syncGcPauseBegin()
    syncMonitorNotify(mon)
    syncMutexUnlock(monMtx)
    gcCoordNapNanos(scratch, 15_000_000)
    check("monitor waiter gated during GC pause",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag4)) == 0u64)
    check("monitor waiter still in saferegion while gated", syncIsThreadInSaferegion(monTid))
    syncGcPauseEnd()
    wMon.get()
    check("monitor waiter woken & completed after GC pause end",
        atomicLoadAcquireU64(syncAddrToU64Ptr(afterFlag4)) == 1u64)
    check("monitor waiter left saferegion", !syncIsThreadInSaferegion(monTid))
    check("monitor waitNode busy==0 after wakeup", syncNodeBusyCount(monNode) == 0u32)

    let _ = sysMunmap(page, 4096u64)
}

func testSaferegionHooksAndHandshakeMirror(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap hooks page", r.isOk())
    let page = r.valU64()
    let hookCtx = page
    let hsInSafeAddr = page + 128u64
    let tidSlot = page + 136u64
    let mtx = page + 256u64
    let mtxHandleSlot = page + 320u64
    let scratch = page + 2048u64

    atomicStoreReleaseU32(syncAddrToU32Ptr(hsInSafeAddr), 0u32)
    check("install saferegion hooks", syncSetSaferegionHooks(testSrEnterHook, testSrLeaveHook, hookCtx))
    check("install ref-resolve hook", syncSetRefResolveHook(testSrResolveHook, hookCtx))

    // Test handshake `inSafe` mirroring + hook token round-trip during live sleep.
    atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot), 0u64)
    let wHook = spawn {
        let _ = syncBindThreadHandshakeSafePtr(hsInSafeAddr)
        atomicStoreReleaseU64(syncAddrToU64Ptr(tidSlot), syncCurrentTid())
        syncSleepNanosSaferegion(20_000_000)
        let _ = syncBindThreadHandshakeSafePtr(0u64)
    }
    let wTid = waitUntilWorkerInSaferegion(tidSlot, scratch, 5000)
    check("hook worker entered saferegion", wTid != 0u64)
    check("handshake inSafe word mirrored == 1 while parked",
        atomicLoadU32(syncAddrToU32Ptr(hsInSafeAddr), MEMORY_ORDER_ACQUIRE) == 1u32)
    wHook.get()
    check("handshake inSafe word mirrored == 0 after leave",
        atomicLoadU32(syncAddrToU32Ptr(hsInSafeAddr), MEMORY_ORDER_ACQUIRE) == 0u32)
    check("enter hook fired >= 1", atomicLoadAcquireU64(syncAddrToU64Ptr(hookCtx + HOOK_CTX_OFF_ENTERS)) >= 1u64)
    checkEqU64("enter hook count == leave hook count",
        atomicLoadAcquireU64(syncAddrToU64Ptr(hookCtx + HOOK_CTX_OFF_ENTERS)),
        atomicLoadAcquireU64(syncAddrToU64Ptr(hookCtx + HOOK_CTX_OFF_LEAVES)))
    checkEqU64("leave hook received exact 64-bit token from enter hook",
        atomicLoadAcquireU64(syncAddrToU64Ptr(hookCtx + HOOK_CTX_OFF_LAST_TOK)),
        wTid ^ 0xA5A5_5A5A_1234_5678u64)

    // Test colored-pointer load barrier hook (`TEST_COLOR_TAG_MASK` stripped by `testSrResolveHook`).
    // If `syncMutexLockSlowPathSafe` tried to dereference the raw tagged handle value without
    // going through `syncResolveObjHandle`, it would immediately SIGSEGV!
    let _ = syncMutexInit(mtx)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mtxHandleSlot), mtx | TEST_COLOR_TAG_MASK)
    syncMutexLockSafe(mtxHandleSlot)
    check("colored-pointer mutex CheckStatusSafe == true", syncMutexCheckStatusSafe(mtxHandleSlot))
    let wColored = spawn {
        syncMutexLockSlowPathSafe(mtxHandleSlot)
        syncMutexUnlockSafe(mtxHandleSlot)
    }
    gcCoordNapNanos(scratch, 10_000_000)
    syncMutexUnlockSafe(mtxHandleSlot)
    wColored.get()
    check("resolve hook invoked across colored mutex slow path",
        atomicLoadAcquireU64(syncAddrToU64Ptr(hookCtx + HOOK_CTX_OFF_RESOLVES)) >= 4u64)

    syncClearRefResolveHook()
    syncClearSaferegionHooks()
    let _ = sysMunmap(page, 4096u64)
}

// True moving-GC relocation test with hardware `mprotect(PROT_NONE)` trap on old pages:
// While a worker is parked in saferegion on each primitive, the GC coordinator copies the
// managed object(s) to a fresh page, updates the handle slot(s), and marks the old page
// `VMEM_PROT_NONE` BEFORE waking the worker! Any stale pre-park pointer access triggers
// an immediate kernel SIGSEGV.
func testMovingGcRelocationWithProtNoneTrap(): Unit {
    let rCtrl = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap relocation ctrl page", rCtrl.isOk())
    let ctrl = rCtrl.valU64()
    let scratch = ctrl + 2048u64

    // --- (A) `syncMutexLockSlowPathSafe` across live relocation + PROT_NONE ---
    let pMtx1 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let pMtx2 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let mtxSlot = ctrl + 0u64
    let mtxTidSlot = ctrl + 8u64
    let mtxDone = ctrl + 16u64
    let _ = syncMutexInit(pMtx1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mtxSlot), pMtx1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mtxTidSlot), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mtxDone), 0u64)
    syncMutexLockSafe(mtxSlot)
    let wRelocMtx = spawn {
        atomicStoreReleaseU64(syncAddrToU64Ptr(mtxTidSlot), syncCurrentTid())
        syncMutexLockSlowPathSafe(mtxSlot)
        let ok = syncMutexCheckStatusSafe(mtxSlot)
        syncMutexUnlockSafe(mtxSlot)
        if (ok) {
            atomicStoreReleaseU64(syncAddrToU64Ptr(mtxDone), 1u64)
        }
    }
    let relocMtxTid = waitUntilWorkerInSaferegion(mtxTidSlot, scratch, 5000)
    check("reloc-mutex waiter parked in saferegion", relocMtxTid != 0u64)
    let _ = syncGcPauseBegin()
    copyBytesU64(pMtx2, pMtx1, CJ_MUTEX_BYTES)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mtxSlot), pMtx2)
    check("mprotect(PROT_NONE) old mutex page", sysMprotect(pMtx1, 4096u64, VMEM_PROT_NONE).isOk())
    syncMutexUnlockSafe(mtxSlot)
    syncGcPauseEnd()
    wRelocMtx.get()
    check("reloc-mutex waiter re-resolved new page & acquired without touching old page",
        atomicLoadAcquireU64(syncAddrToU64Ptr(mtxDone)) == 1u64)
    check("reloc-mutex unlocked cleanly on new page", syncMutexTryLockSafe(mtxSlot))
    syncMutexUnlockSafe(mtxSlot)
    let _ = sysMunmap(pMtx1, 4096u64)
    let _ = sysMunmap(pMtx2, 4096u64)

    // --- (B) `syncFutureWaitSafe` across live relocation + PROT_NONE ---
    let pFut1 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let pFut2 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let futSlot = ctrl + 32u64
    let futTidSlot = ctrl + 40u64
    let futDone = ctrl + 48u64
    syncFutureInit(pFut1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(futSlot), pFut1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(futTidSlot), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(futDone), 0u64)
    let wRelocFut = spawn {
        atomicStoreReleaseU64(syncAddrToU64Ptr(futTidSlot), syncCurrentTid())
        syncFutureWaitSafe(futSlot, 5_000_000_000)
        if (syncFutureIsCompleteSafe(futSlot)) {
            atomicStoreReleaseU64(syncAddrToU64Ptr(futDone), 1u64)
        }
    }
    let relocFutTid = waitUntilWorkerInSaferegion(futTidSlot, scratch, 5000)
    check("reloc-future waiter parked in saferegion", relocFutTid != 0u64)
    let _ = syncGcPauseBegin()
    copyBytesU64(pFut2, pFut1, CJ_FUTURE_MIN_BYTES)
    atomicStoreReleaseU64(syncAddrToU64Ptr(futSlot), pFut2)
    check("mprotect(PROT_NONE) old future page", sysMprotect(pFut1, 4096u64, VMEM_PROT_NONE).isOk())
    syncFutureNotifyAllSafe(futSlot)
    syncGcPauseEnd()
    wRelocFut.get()
    check("reloc-future waiter re-resolved new page & observed completion",
        atomicLoadAcquireU64(syncAddrToU64Ptr(futDone)) == 1u64)
    let _ = sysMunmap(pFut1, 4096u64)
    let _ = sysMunmap(pFut2, 4096u64)

    // --- (C) `syncMonitorWaitSafe` across DOUBLE relocation (condvar park + mutex re-acquire park!) ---
    let pMon1 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let pMon2 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let pMon3 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let monSlot = ctrl + 64u64
    let monTidSlot = ctrl + 72u64
    let monResult = ctrl + 80u64
    let mtxOff = 128u64
    let _ = syncMutexInit(pMon1 + mtxOff)
    rawWriteU64(pMon1 + CJ_MONITOR_OFF_MUTEX_PTR, pMon1 + mtxOff)
    let _ = syncWaitQueueForMonitorInit(pMon1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monSlot), pMon1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monTidSlot), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monResult), 0u64)

    let wRelocMon = spawn {
        // Lock depth 2 on initial page1 mutex
        let initMtx = rawReadU64(syncResolveObjHandle(monSlot) + CJ_MONITOR_OFF_MUTEX_PTR)
        syncMutexLock(initMtx)
        syncMutexLock(initMtx)
        atomicStoreReleaseU64(syncAddrToU64Ptr(monTidSlot), syncCurrentTid())
        let woke = syncMonitorWaitSafe(monSlot, 5_000_000_000)
        // After waking across TWO relocations, resolve final page3 mutex!
        let finalMon = syncResolveObjHandle(monSlot)
        let finalMtx = syncResolveObjHandle(finalMon + CJ_MONITOR_OFF_MUTEX_PTR)
        let depth = rawReadU64(finalMtx + CJ_MUTEX_OFF_OWN_COUNT)
        let held = syncMutexCheckStatus(finalMtx)
        syncMutexUnlock(finalMtx)
        syncMutexUnlock(finalMtx)
        if (woke && held && depth == 2u64 && finalMon == pMon3) {
            atomicStoreReleaseU64(syncAddrToU64Ptr(monResult), 2u64)
        }
    }
    let relocMonTid = waitUntilWorkerInSaferegion(monTidSlot, scratch, 5000)
    check("reloc-monitor waiter parked in saferegion #1 (condvar)", relocMonTid != 0u64)
    // Lock page1 mutex, relocate page1 -> page2, notify while STILL holding page2 mutex!
    syncMutexLock(pMon1 + mtxOff)
    let _ = syncGcPauseBegin()
    copyBytesU64(pMon2, pMon1, CJ_MONITOR_BYTES)
    copyBytesU64(pMon2 + mtxOff, pMon1 + mtxOff, CJ_MUTEX_BYTES)
    rawWriteU64(pMon2 + CJ_MONITOR_OFF_MUTEX_PTR, pMon2 + mtxOff)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monSlot), pMon2)
    check("mprotect(PROT_NONE) monitor page1", sysMprotect(pMon1, 4096u64, VMEM_PROT_NONE).isOk())
    syncMonitorNotifySafe(monSlot)
    syncGcPauseEnd()

    // Wait until worker wakes from condvar, contends on page2 mutex, and parks in saferegion #2!
    var waited2 = false
    var k: Int64 = 0
    while (k < 5000) {
        let mtx2Node = atomicLoadAcquireU64(syncAddrToU64Ptr(pMon2 + mtxOff + CJ_MUTEX_OFF_WAIT_NATIVE))
        if (mtx2Node != 0u64 && syncNodeBusyCount(mtx2Node) == 1u32 && syncIsThreadInSaferegion(relocMonTid)) {
            waited2 = true
            break
        }
        gcCoordNapNanos(scratch, 200_000)
        k = k + 1
    }
    check("reloc-monitor waiter parked in saferegion #2 (mutex re-acquire)", waited2)

    // Second relocation: page2 -> page3 while parked on mutex re-acquisition!
    let _ = syncGcPauseBegin()
    copyBytesU64(pMon3, pMon2, CJ_MONITOR_BYTES)
    copyBytesU64(pMon3 + mtxOff, pMon2 + mtxOff, CJ_MUTEX_BYTES)
    rawWriteU64(pMon3 + CJ_MONITOR_OFF_MUTEX_PTR, pMon3 + mtxOff)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monSlot), pMon3)
    check("mprotect(PROT_NONE) monitor page2", sysMprotect(pMon2, 4096u64, VMEM_PROT_NONE).isOk())
    syncMutexUnlock(pMon3 + mtxOff)
    syncGcPauseEnd()
    wRelocMon.get()
    checkEqU64("reloc-monitor survived DOUBLE relocation with ownCount==2 on page3",
        atomicLoadAcquireU64(syncAddrToU64Ptr(monResult)), 2u64)
    let _ = sysMunmap(pMon1, 4096u64)
    let _ = sysMunmap(pMon2, 4096u64)
    let _ = sysMunmap(pMon3, 4096u64)

    // --- (D) `syncMultiConditionMonitorWaitSafe` across live relocation + PROT_NONE ---
    let pMcm1 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let pMcm2 = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64).valU64()
    let mcmSlot = ctrl + 96u64
    let wqSlot = ctrl + 104u64
    let mcmTidSlot = ctrl + 112u64
    let mcmDone = ctrl + 120u64
    let wqOff = 64u64
    let _ = syncMutexInit(pMcm1 + mtxOff)
    rawWriteU64(pMcm1 + CJ_MCM_OFF_MUTEX_PTR, pMcm1 + mtxOff)
    let _ = syncWaitQueueInit(pMcm1 + wqOff)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mcmSlot), pMcm1)
    atomicStoreReleaseU64(syncAddrToU64Ptr(wqSlot), pMcm1 + wqOff)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mcmTidSlot), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mcmDone), 0u64)

    let wRelocMcm = spawn {
        let initMtx = rawReadU64(syncResolveObjHandle(mcmSlot) + CJ_MCM_OFF_MUTEX_PTR)
        syncMutexLock(initMtx)
        syncMutexLock(initMtx)
        atomicStoreReleaseU64(syncAddrToU64Ptr(mcmTidSlot), syncCurrentTid())
        let woke = syncMultiConditionMonitorWaitSafe(mcmSlot, wqSlot, 5_000_000_000)
        let finalMcm = syncResolveObjHandle(mcmSlot)
        let finalMtx = syncResolveObjHandle(finalMcm + CJ_MCM_OFF_MUTEX_PTR)
        let depth = rawReadU64(finalMtx + CJ_MUTEX_OFF_OWN_COUNT)
        let held = syncMutexCheckStatus(finalMtx)
        syncMutexUnlock(finalMtx)
        syncMutexUnlock(finalMtx)
        if (woke && held && depth == 2u64 && finalMcm == pMcm2) {
            atomicStoreReleaseU64(syncAddrToU64Ptr(mcmDone), 1u64)
        }
    }
    let relocMcmTid = waitUntilWorkerInSaferegion(mcmTidSlot, scratch, 5000)
    check("reloc-mcm waiter parked in saferegion", relocMcmTid != 0u64)
    syncMutexLock(pMcm1 + mtxOff)
    let _ = syncGcPauseBegin()
    copyBytesU64(pMcm2, pMcm1, CJ_MCM_BYTES)
    copyBytesU64(pMcm2 + wqOff, pMcm1 + wqOff, CJ_WQ_BYTES)
    copyBytesU64(pMcm2 + mtxOff, pMcm1 + mtxOff, CJ_MUTEX_BYTES)
    rawWriteU64(pMcm2 + CJ_MCM_OFF_MUTEX_PTR, pMcm2 + mtxOff)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mcmSlot), pMcm2)
    atomicStoreReleaseU64(syncAddrToU64Ptr(wqSlot), pMcm2 + wqOff)
    check("mprotect(PROT_NONE) mcm page1", sysMprotect(pMcm1, 4096u64, VMEM_PROT_NONE).isOk())
    syncMultiConditionMonitorNotifySafe(mcmSlot, wqSlot)
    syncMutexUnlock(pMcm2 + mtxOff)
    syncGcPauseEnd()
    wRelocMcm.get()
    check("reloc-mcm waiter survived relocation with ownCount==2 on page2",
        atomicLoadAcquireU64(syncAddrToU64Ptr(mcmDone)) == 1u64)
    let _ = sysMunmap(pMcm1, 4096u64)
    let _ = sysMunmap(pMcm2, 4096u64)
    let _ = sysMunmap(ctrl, 4096u64)
}

func testSyncThreadObjectNanoTimeAndWqWrappers(): Unit {
    check("syncLiveIsThreadObjectInited starts false", !syncLiveIsThreadObjectInited())
    let _ = syncLiveSetCurrentThreadObject(0xBEEF_F00Du64)
    check("syncLiveIsThreadObjectInited true after set", syncLiveIsThreadObjectInited())
    check("syncLiveGetCurrentThreadObject matches", syncLiveGetCurrentThreadObject() == 0xBEEF_F00Du64)
    let _ = syncLiveSetCurrentThreadObject(0u64)
    check("syncLiveIsThreadObjectInited cleared", !syncLiveIsThreadObjectInited())

    let n0 = syncLiveReferenceNanoTime()
    let n1 = syncLiveReferenceNanoTime()
    check("syncLiveReferenceNanoTime monotonic", n0 > 0 && n1 >= n0)

    let mem = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap wq/sem test page", mem.isOk())
    let base = mem.valU64()
    check("syncLiveNewWaitQueue == 0", syncLiveNewWaitQueue(base) == 0i32)
    check("syncLiveNewSem == 0", syncLiveNewSem(base + 256u64) == 0i32)
    let _ = syncLiveSemRelease(base + 256u64)
    let _ = syncLiveSemAcquire(base + 256u64, false)
    let _ = sysMunmap(base, 4096u64)
}

main(): Int64 {
    @When[os == "Linux"]
    let _ = testSyncClock()
    testAsmSyncHookCallArgumentPassing()
    testMutexReentrantAndContended()
    testFutureTimeoutAndNotifyAll()
    testMonitorAndMultiCondition()
    testSaferegionNestedAndGcPauseGate()
    testMutexStarvationHandoff()
    testSaferegionLiveBlockingAllFourPrimitives()
    testSaferegionHooksAndHandshakeMirror()
    testMovingGcRelocationWithProtNoneTrap()
    testSyncThreadObjectNanoTimeAndWqWrappers()
    println("[rt_sync_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
