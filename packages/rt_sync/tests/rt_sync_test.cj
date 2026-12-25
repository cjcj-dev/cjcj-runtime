// Comprehensive Single-Threaded & Multi-Threaded Test Suite for `rt_sync`
// (`CJMutex`, `CJFuture`, `CJMonitor`, `CJWaitQueue`, `CJMultiConditionMonitor`, `CJCJ_MRT_Sleep`).

package rt_sync_test

import std.collection.ArrayList
import rt_sync.*
import rt_mem.{rawReadU64, rawWriteU64}
import rt_sys.{sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}

var g_passed: Int64 = 0
var g_failed: Int64 = 0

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

func testMutexReentrantAndContended(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap mutex page", r.isOk())
    let page = r.valU64()
    let mtx = page
    let counterAddr = page + 128u64

    let rc = unsafe { CJCJ_MCC_MutexInit(mtx) }
    check("MutexInit rc==0", rc == 0i32)
    check("initial CheckStatus == false", !(unsafe { CJCJ_MCC_MutexCheckStatus(mtx) }))
    check("TryLock succeeds", unsafe { CJCJ_MCC_MutexTryLock(mtx) })
    check("LOCKED bit == 4 (LLVM opt ABI)", (rawReadU64(mtx + CJ_MUTEX_OFF_STATE) & MUTEX_STATE_LOCKED) == 4u64)
    check("CheckStatus == true after TryLock", unsafe { CJCJ_MCC_MutexCheckStatus(mtx) })

    // Reentrant lock depth 3
    unsafe { CJCJ_MCC_MutexLock(mtx) }
    check("TryLock reentrant succeeds", unsafe { CJCJ_MCC_MutexTryLock(mtx) })
    checkEqU64("ownCount == 3", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 3u64)

    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    checkEqU64("ownCount == 2", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 2u64)
    check("still held at depth 2", unsafe { CJCJ_MCC_MutexCheckStatus(mtx) })

    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    checkEqU64("ownCount == 0", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 0u64)
    check("CheckStatus == false after full unlock", !(unsafe { CJCJ_MCC_MutexCheckStatus(mtx) }))

    // 6-thread contended increment stress: 6 * 2000 == 12000 exact!
    rawWriteU64(counterAddr, 0u64)
    let futs = ArrayList<Future<Unit>>()
    var t: Int64 = 0
    while (t < 6) {
        let f = spawn {
            var k: Int64 = 0
            while (k < 2000) {
                unsafe { CJCJ_MCC_MutexLock(mtx) }
                let cur = rawReadU64(counterAddr)
                rawWriteU64(counterAddr, cur + 1u64)
                unsafe { CJCJ_MCC_MutexUnlock(mtx) }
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
    check("mutex unlocked after stress", !(unsafe { CJCJ_MCC_MutexCheckStatus(mtx) }))

    let _ = sysMunmap(page, 4096u64)
}

func testFutureTimeoutAndNotifyAll(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap future page", r.isOk())
    let fut = r.valU64()

    unsafe { CJCJ_MCC_FutureInit(fut) }
    check("FutureIsComplete initial == false", !(unsafe { CJCJ_MCC_FutureIsComplete(fut) }))

    // Short timed wait (10ms) must return promptly without hanging
    let t0 = syncMonotonicNanos()
    unsafe { CJCJ_MRT_FutureWait(fut, 10_000_000) }
    let elapsed = syncMonotonicNanos() - t0
    check("FutureWait(10ms) timed out cleanly", !(unsafe { CJCJ_MCC_FutureIsComplete(fut) }))
    check("FutureWait(10ms) waited >= 5ms", elapsed >= 5_000_000u64)

    // Spawn 3 waiters, then notifyAll from producer thread
    let wokenAddr = fut + 256u64
    rawWriteU64(wokenAddr, 0u64)
    let mtx = fut + 512u64
    let _ = unsafe { CJCJ_MCC_MutexInit(mtx) }

    let waiters = ArrayList<Future<Unit>>()
    var i: Int64 = 0
    while (i < 3) {
        waiters.add(spawn {
            unsafe { CJCJ_MRT_FutureWait(fut, 5_000_000_000) }
            if (unsafe { CJCJ_MCC_FutureIsComplete(fut) }) {
                unsafe { CJCJ_MCC_MutexLock(mtx) }
                rawWriteU64(wokenAddr, rawReadU64(wokenAddr) + 1u64)
                unsafe { CJCJ_MCC_MutexUnlock(mtx) }
            }
        })
        i = i + 1
    }
    unsafe { CJCJ_MRT_Sleep(15_000_000) } // 15ms so waiters park
    unsafe { CJCJ_MCC_FutureNotifyAll(fut) }
    for (w in waiters) {
        w.get()
    }
    check("FutureIsComplete == true after NotifyAll", unsafe { CJCJ_MCC_FutureIsComplete(fut) })
    checkEqU64("all 3 future waiters woke", rawReadU64(wokenAddr), 3u64)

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

    let _ = unsafe { CJCJ_MCC_MutexInit(mtx) }
    rawWriteU64(mon + CJ_MONITOR_OFF_MUTEX_PTR, mtx)
    check("WaitQueueForMonitorInit == 0", unsafe { CJCJ_MCC_WaitQueueForMonitorInit(mon) } == 0i32)

    // Timed wait with reentrant lock depth 2 must return false & preserve ownCount==2
    unsafe { CJCJ_MCC_MutexLock(mtx) }
    unsafe { CJCJ_MCC_MutexLock(mtx) }
    let wRes = unsafe { CJCJ_MCC_MonitorWait(mon, 10_000_000) }
    check("MonitorWait timed out -> false", !wRes)
    checkEqU64("ownCount preserved == 2 after MonitorWait", rawReadU64(mtx + CJ_MUTEX_OFF_OWN_COUNT), 2u64)
    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    unsafe { CJCJ_MCC_MutexUnlock(mtx) }

    // Producer-consumer handoff via MonitorWait + MonitorNotify
    rawWriteU64(flagAddr, 0u64)
    let consumer = spawn {
        unsafe { CJCJ_MCC_MutexLock(mtx) }
        while (rawReadU64(flagAddr) == 0u64) {
            let _ = unsafe { CJCJ_MCC_MonitorWait(mon, 5_000_000_000) }
        }
        let v = rawReadU64(flagAddr)
        unsafe { CJCJ_MCC_MutexUnlock(mtx) }
        return v
    }
    unsafe { CJCJ_MRT_Sleep(15_000_000) }
    unsafe { CJCJ_MCC_MutexLock(mtx) }
    rawWriteU64(flagAddr, 777u64)
    unsafe { CJCJ_MCC_MonitorNotify(mon) }
    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    checkEqU64("MonitorNotify delivered payload 777", consumer.get(), 777u64)

    // MultiConditionMonitor: two independent wait queues (wqA vs wqB)
    rawWriteU64(mcm + CJ_MCM_OFF_MUTEX_PTR, mtx)
    check("WaitQueueInit A == 0", unsafe { CJCJ_MCC_WaitQueueInit(wqA) } == 0i32)
    check("WaitQueueInit B == 0", unsafe { CJCJ_MCC_WaitQueueInit(wqB) } == 0i32)
    let flagA = page + 768u64
    let flagB = page + 800u64
    rawWriteU64(flagA, 0u64)
    rawWriteU64(flagB, 0u64)

    let waiterA = spawn {
        unsafe { CJCJ_MCC_MutexLock(mtx) }
        while (rawReadU64(flagA) == 0u64) {
            let _ = unsafe { CJCJ_MCC_MultiConditionMonitorWait(mcm, wqA, 5_000_000_000) }
        }
        let v = rawReadU64(flagA)
        unsafe { CJCJ_MCC_MutexUnlock(mtx) }
        return v
    }
    let waiterB = spawn {
        unsafe { CJCJ_MCC_MutexLock(mtx) }
        let woke = unsafe { CJCJ_MCC_MultiConditionMonitorWait(mcm, wqB, 40_000_000) }
        let v = if (woke) { rawReadU64(flagB) } else { 999u64 }
        unsafe { CJCJ_MCC_MutexUnlock(mtx) }
        return v
    }
    unsafe { CJCJ_MRT_Sleep(10_000_000) }
    // Notify ONLY wqA; wqB must NOT be woken and must time out -> 999
    unsafe { CJCJ_MCC_MutexLock(mtx) }
    rawWriteU64(flagA, 123u64)
    unsafe { CJCJ_MCC_MultiConditionMonitorNotifyAll(mcm, wqA) }
    unsafe { CJCJ_MCC_MutexUnlock(mtx) }
    checkEqU64("MultiCondition wqA woken -> 123", waiterA.get(), 123u64)
    checkEqU64("MultiCondition wqB NOT woken by wqA -> 999", waiterB.get(), 999u64)

    let _ = sysMunmap(page, 4096u64)
}

main(): Int64 {
    testMutexReentrantAndContended()
    testFutureTimeoutAndNotifyAll()
    testMonitorAndMultiCondition()
    println("[rt_sync_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
