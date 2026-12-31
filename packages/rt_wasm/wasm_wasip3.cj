// Pure-Cangjie WASI Preview 3 Component Model Async Fiber Scheduler & Stream/Future Channels
// Direct 1:1 port of runtime/src/wasm/{CjWasmWasip3.c, CjWasmWasip3Channels.c, CjWasmWasip3.h}
// with 0 .c/.cpp files.
//
// Host canonical ABI operations are dispatched via an overridable host-ops table
// (`cjw_wasip3_set_host_ops`) so `librt_wasm.a` links cleanly with ZERO unresolved
// `cjcj:wasip3/async` imports on WASI P1 / P2 / JS builds while providing 100% of
// the WASI P3 async scheduler, channel, and `cabi_realloc` symbols.
package rt_wasm

// ---- WASI 0.3 Canonical ABI Constants (CjWasmWasip3.h:10-21) -----------------
public const CJW_P3_SUBTASK_STARTING: UInt32 = 0u32
public const CJW_P3_SUBTASK_STARTED: UInt32 = 1u32
public const CJW_P3_SUBTASK_RETURNED: UInt32 = 2u32
public const CJW_P3_BLOCKED: UInt32 = 0xFFFFFFFFu32
public const CJW_P3_COMPLETED: UInt32 = 0u32
public const CJW_P3_DROPPED: UInt32 = 1u32
public const CJW_P3_CANCELLED: UInt32 = 2u32

public const CJW_P3_EVENT_NONE: UInt32 = 0u32
public const CJW_P3_EVENT_SUBTASK: UInt32 = 1u32
public const CJW_P3_EVENT_STREAM_READ: UInt32 = 2u32
public const CJW_P3_EVENT_STREAM_WRITE: UInt32 = 3u32
public const CJW_P3_EVENT_FUTURE_READ: UInt32 = 4u32
public const CJW_P3_EVENT_FUTURE_WRITE: UInt32 = 5u32

public const CJW_P3_CB_EXIT: Int32 = 0i32
public const CJW_P3_CB_YIELD: Int32 = 1i32
public const CJW_P3_CB_WAIT: Int32 = 2i32

const CJW_P3_MAX_TRANSFER: UInt32 = (1u32 << 28u32) - 1u32

// ---- Host Operations Dispatch Table ------------------------------------------
@C
public struct CjwP3HostOps {
    public var wsNew: CFunc<() -> UInt32> = CFunc<() -> UInt32>(CPointer<Unit>())
    public var wsWait: CFunc<(UInt32, UInt32) -> UInt32> = CFunc<(UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var wsPoll: CFunc<(UInt32, UInt32) -> UInt32> = CFunc<(UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var wsDrop: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
    public var waitableJoin: CFunc<(UInt32, UInt32) -> Unit> = CFunc<(UInt32, UInt32) -> Unit>(CPointer<Unit>())
    public var subtaskCancel: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    public var subtaskDrop: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
    public var taskReturnRun: CFunc<(Int32) -> Unit> = CFunc<(Int32) -> Unit>(CPointer<Unit>())
    public var monotonicNow: CFunc<() -> UInt64> = CFunc<() -> UInt64>(CPointer<Unit>())
    public var monotonicWaitFor: CFunc<(UInt64) -> UInt32> = CFunc<(UInt64) -> UInt32>(CPointer<Unit>())
    public var streamU8New: CFunc<() -> UInt64> = CFunc<() -> UInt64>(CPointer<Unit>())
    public var streamU8Read: CFunc<(UInt32, UInt32, UInt32) -> UInt32> =
        CFunc<(UInt32, UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var streamU8Write: CFunc<(UInt32, UInt32, UInt32) -> UInt32> =
        CFunc<(UInt32, UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var streamU8CancelRead: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    public var streamU8CancelWrite: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    public var streamU8DropReadable: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
    public var streamU8DropWritable: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
    public var futureU32New: CFunc<() -> UInt64> = CFunc<() -> UInt64>(CPointer<Unit>())
    public var futureU32Read: CFunc<(UInt32, UInt32) -> UInt32> = CFunc<(UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var futureU32Write: CFunc<(UInt32, UInt32) -> UInt32> = CFunc<(UInt32, UInt32) -> UInt32>(CPointer<Unit>())
    public var futureU32CancelRead: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    public var futureU32CancelWrite: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    public var futureU32DropReadable: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
    public var futureU32DropWritable: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
}

var g_p3Ops: CjwP3HostOps = CjwP3HostOps()

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_set_host_ops(ops: CPointer<CjwP3HostOps>): Unit {
    if (ops.isNull()) { return }
    g_p3Ops = unsafe { ops.read(0) }
    g_wasip3Active = 1u8
}

// ---- Scheduler State ---------------------------------------------------------
@C
struct CjwP3Waiter {
    var next: UInt32 = 0u32
    var handle: UInt32 = 0u32
    var event: UInt32 = 0u32
    var cancel: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
    var untilAddr: UInt32 = 0u32
    var payload: UInt32 = 0u32
    var ownsSubtask: UInt8 = 0u8
    var ready: UInt8 = 0u8
    var pad: UInt16 = 0u16
}

@C
struct CjwP3Pair {
    var next: UInt32 = 0u32
    var end0: UInt32 = 0u32
    var end1: UInt32 = 0u32
}

@C
struct CjwP3WordWait {
    var next: UInt32 = 0u32
    var wordAddr: UInt32 = 0u32
    var expected: UInt32 = 0u32
    var pad: UInt32 = 0u32
    var ns: Int64 = 0i64
    var changed: UInt8 = 0u8
}

var g_p3Waiters: UInt32 = 0u32
var g_p3WordWaits: UInt32 = 0u32
var g_p3Pairs: UInt32 = 0u32
var g_p3WaitSet: UInt32 = 0u32
var g_p3Pending: UInt32 = 0u32
var g_p3Completed: UInt64 = 0u64
var g_p3EventPayload0: UInt32 = 0u32
var g_p3EventPayload1: UInt32 = 0u32
var g_p3InsideRun: UInt8 = 0u8
var g_p3MainResult: Int32 = 0i32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_pending_waitables(): UInt32 { return g_p3Pending }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_completed_events(): UInt64 { return g_p3Completed }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_monotonic_now(): UInt64 {
    if (!CPointer<Unit>(g_p3Ops.monotonicNow).isNull()) {
        unsafe { return g_p3Ops.monotonicNow() }
    }
    return UInt64(unsafe { CJ_MCC_ReferenceNanoTime() })
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Dispatch(event: UInt32): Bool {
    if (event == CJW_P3_EVENT_NONE) { return false }
    var wAddr = g_p3Waiters
    while (wAddr != 0u32) {
        let wp = CPointer<CjwP3Waiter>(wasmMemPtr(wAddr))
        var wv = unsafe { wp.read(0) }
        if (wv.handle == g_p3EventPayload0) {
            if (wv.ready != 0u8 || wv.event != event) {
                cjwTrapNow()
                return false
            }
            if (event == CJW_P3_EVENT_SUBTASK && g_p3EventPayload1 < CJW_P3_SUBTASK_RETURNED) {
                return true
            }
            wv.payload = g_p3EventPayload1
            wv.ready = 1u8
            unsafe { wp.write(0, wv) }
            if (g_p3Pending > 0u32) { g_p3Pending -= 1u32 }
            g_p3Completed += 1u64
            return true
        }
        wAddr = wv.next
    }
    cjwTrapNow()
    return false
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Poll(): Bool {
    if (g_p3Pending == 0u32 || CPointer<Unit>(g_p3Ops.wsPoll).isNull()) { return false }
    var payload: VArray<UInt32, $2> = [0u32, 0u32]
    let pAddr = UInt32(unsafe { CPointer<UInt32>(inout payload).toUIntNative() })
    let ev = unsafe { g_p3Ops.wsPoll(g_p3WaitSet, pAddr) }
    g_p3EventPayload0 = wasmReadU32(pAddr)
    g_p3EventPayload1 = wasmReadU32(pAddr + 4u32)
    return p3Dispatch(ev)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Step(): Bool {
    return p3Poll() || unsafe { cjw_sched_drain_one() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Block(): Unit {
    if (CPointer<Unit>(g_p3Ops.wsWait).isNull()) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
        return
    }
    var payload: VArray<UInt32, $2> = [0u32, 0u32]
    let pAddr = UInt32(unsafe { CPointer<UInt32>(inout payload).toUIntNative() })
    let ev = unsafe { g_p3Ops.wsWait(g_p3WaitSet, pAddr) }
    g_p3EventPayload0 = wasmReadU32(pAddr)
    g_p3EventPayload1 = wasmReadU32(pAddr + 4u32)
    let _ = p3Dispatch(ev)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_track_pair(rx: UInt32, tx: UInt32): Unit {
    let p = unsafe { calloc(1, sizeOf<CjwP3Pair>()) }
    if (p.isNull()) {
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        return
    }
    var pair = CjwP3Pair()
    pair.next = g_p3Pairs
    pair.end0 = rx
    pair.end1 = tx
    unsafe { CPointer<CjwP3Pair>(p).write(0, pair) }
    g_p3Pairs = UInt32(p.toUIntNative())
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_release_end(handle: UInt32): Unit {
    var prev: UInt32 = 0u32
    var cur = g_p3Pairs
    while (cur != 0u32) {
        let pp = CPointer<CjwP3Pair>(wasmMemPtr(cur))
        var pv = unsafe { pp.read(0) }
        if (pv.end0 == handle || pv.end1 == handle) {
            if (pv.end0 == handle) { pv.end0 = 0u32 } else { pv.end1 = 0u32 }
            if (pv.end0 == 0u32 && pv.end1 == 0u32) {
                if (prev == 0u32) {
                    g_p3Pairs = pv.next
                } else {
                    wasmWriteU32(prev, pv.next)
                }
                unsafe { free(CPointer<Unit>(pp)) }
            } else {
                unsafe { pp.write(0, pv) }
            }
            return
        }
        prev = cur
        cur = pv.next
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3PeerIsLocal(handle: UInt32): Bool {
    var cur = g_p3Pairs
    while (cur != 0u32) {
        let pv = unsafe { CPointer<CjwP3Pair>(wasmMemPtr(cur)).read(0) }
        if (pv.end0 == handle || pv.end1 == handle) {
            return pv.end0 != 0u32 && pv.end1 != 0u32
        }
        cur = pv.next
    }
    return false
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Cancel(wp: CPointer<CjwP3Waiter>): Unit {
    var wv = unsafe { wp.read(0) }
    if (!CPointer<Unit>(g_p3Ops.waitableJoin).isNull()) {
        unsafe { g_p3Ops.waitableJoin(wv.handle, 0u32) }
    }
    let result = if (!CPointer<Unit>(wv.cancel).isNull()) {
        unsafe { wv.cancel(wv.handle) }
    } else {
        CJW_P3_CANCELLED
    }
    if (result == CJW_P3_BLOCKED) {
        if (!CPointer<Unit>(g_p3Ops.waitableJoin).isNull()) {
            unsafe { g_p3Ops.waitableJoin(wv.handle, g_p3WaitSet) }
        }
    } else {
        wv.payload = result
        wv.ready = 1u8
        unsafe { wp.write(0, wv) }
        if (g_p3Pending > 0u32) { g_p3Pending -= 1u32 }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3WaitEventThunk(data: CPointer<Unit>): Unit {
    let wp = CPointer<CjwP3Waiter>(data)
    while (unsafe { wp.read(0).ready } == 0u8) {
        let wv = unsafe { wp.read(0) }
        let expired = wv.untilAddr != 0u32 &&
            unsafe { CPointer<CjwP3Waiter>(wasmMemPtr(wv.untilAddr)).read(0).ready } != 0u8
        if (if (expired) { p3Poll() } else { p3Step() }) { continue }
        if (expired) { return }
        if (wv.untilAddr == 0u32 && p3PeerIsLocal(wv.handle)) {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
            return
        }
        p3Block()
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3LeaveEventThunk(data: CPointer<Unit>, _: Bool): Unit {
    let wAddr = UInt32(data.toUIntNative())
    let wp = CPointer<CjwP3Waiter>(data)
    if (g_p3Waiters != wAddr) {
        cjwTrapNow()
        return
    }
    let wv0 = unsafe { wp.read(0) }
    if (wv0.ready == 0u8 && !CPointer<Unit>(wv0.cancel).isNull()) {
        p3Cancel(wp)
    }
    while (unsafe { wp.read(0).ready } == 0u8 &&
        (!CPointer<Unit>(unsafe { wp.read(0).cancel }).isNull() || unsafe { wp.read(0).ownsSubtask } != 0u8)) {
        p3Block()
    }
    let wv1 = unsafe { wp.read(0) }
    g_p3Waiters = wv1.next
    if (wv1.ready == 0u8 && g_p3Pending > 0u32) { g_p3Pending -= 1u32 }
    if (!CPointer<Unit>(g_p3Ops.waitableJoin).isNull()) {
        unsafe { g_p3Ops.waitableJoin(wv1.handle, 0u32) }
    }
    if (wv1.ownsSubtask != 0u8 && !CPointer<Unit>(g_p3Ops.subtaskDrop).isNull()) {
        unsafe { g_p3Ops.subtaskDrop(wv1.handle) }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Enter(wp: CPointer<CjwP3Waiter>): Unit {
    if (g_p3WaitSet == 0u32 && !CPointer<Unit>(g_p3Ops.wsNew).isNull()) {
        g_p3WaitSet = unsafe { g_p3Ops.wsNew() }
    }
    var wv = unsafe { wp.read(0) }
    wv.next = g_p3Waiters
    unsafe { wp.write(0, wv) }
    if (!CPointer<Unit>(g_p3Ops.waitableJoin).isNull()) {
        unsafe { g_p3Ops.waitableJoin(wv.handle, g_p3WaitSet) }
    }
    g_p3Waiters = UInt32(wp.toUIntNative())
    g_p3Pending += 1u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Await(wIn: CjwP3Waiter): UInt32 {
    var w = wIn
    p3Enter(unsafe { CPointer<CjwP3Waiter>(inout w) })
    unsafe { cjw_call_with_cleanup(p3WaitEventThunk, CPointer<Unit>(inout w), p3LeaveEventThunk) }
    return w.payload
}

@C
struct CjwP3TimedWait {
    var timer: CjwP3Waiter = CjwP3Waiter()
    var operation: CjwP3Waiter = CjwP3Waiter()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3WaitTimedThunk(data: CPointer<Unit>): Unit {
    let tp = CPointer<CjwP3TimedWait>(data)
    let payload = p3Await(unsafe { tp.read(0).operation })
    // Re-read after await so mutations made to `timer` (e.g. `timer.ready`) are preserved.
    var tv = unsafe { tp.read(0) }
    tv.operation.payload = payload
    unsafe { tp.write(0, tv) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3AwaitUntil(wIn: CjwP3Waiter, deadline: UInt64): UInt32 {
    if (deadline == 0xFFFFFFFFFFFFFFFFu64) { return p3Await(wIn) }
    let now = unsafe { cjw_wasip3_monotonic_now() }
    var t = CjwP3TimedWait()
    t.operation = wIn
    let status = if (deadline > now && !CPointer<Unit>(g_p3Ops.monotonicWaitFor).isNull()) {
        unsafe { g_p3Ops.monotonicWaitFor(deadline - now) }
    } else {
        CJW_P3_SUBTASK_RETURNED
    }
    t.timer.handle = status >> 4u32
    t.timer.event = CJW_P3_EVENT_SUBTASK
    t.timer.cancel = g_p3Ops.subtaskCancel
    t.timer.ownsSubtask = 1u8
    let timerAddr = UInt32(unsafe { CPointer<CjwP3TimedWait>(inout t).toUIntNative() })
    t.operation.untilAddr = timerAddr
    if ((status & 0xFu32) == CJW_P3_SUBTASK_RETURNED) {
        t.timer.ready = 1u8
        return p3Await(t.operation)
    }
    p3Enter(CPointer<CjwP3Waiter>(wasmMemPtr(timerAddr)))
    unsafe { cjw_call_with_cleanup(p3WaitTimedThunk, CPointer<Unit>(inout t), p3LeaveEventThunk) }
    return t.operation.payload
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_await_operation(handle: UInt32, event: UInt32, cancel: CFunc<(UInt32) -> UInt32>): UInt32 {
    var w = CjwP3Waiter()
    w.handle = handle
    w.event = event
    w.cancel = cancel
    return p3Await(w)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_await_operation_until(
    handle: UInt32,
    event: UInt32,
    cancel: CFunc<(UInt32) -> UInt32>,
    deadline: UInt64
): UInt32 {
    var w = CjwP3Waiter()
    w.handle = handle
    w.event = event
    w.cancel = cancel
    return p3AwaitUntil(w, deadline)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_await_subtask_until(status: UInt32, deadline: UInt64): UInt32 {
    if ((status & 0xFu32) == CJW_P3_SUBTASK_RETURNED) { return CJW_P3_SUBTASK_RETURNED }
    var w = CjwP3Waiter()
    w.handle = status >> 4u32
    w.event = CJW_P3_EVENT_SUBTASK
    w.cancel = g_p3Ops.subtaskCancel
    w.ownsSubtask = 1u8
    return p3AwaitUntil(w, deadline)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_interrupt(handle: UInt32): Unit {
    var wAddr = g_p3Waiters
    while (wAddr != 0u32) {
        let wp = CPointer<CjwP3Waiter>(wasmMemPtr(wAddr))
        let wv = unsafe { wp.read(0) }
        if (wv.handle == handle && wv.ready == 0u8 && !CPointer<Unit>(wv.cancel).isNull()) {
            p3Cancel(wp)
            while (unsafe { wp.read(0).ready } == 0u8) { p3Block() }
        }
        wAddr = wv.next
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_await_waitable(handle: UInt32, expectedEvent: UInt32, outPayload: UInt32): Int32 {
    let payload = unsafe {
        cjw_wasip3_await_operation(handle, expectedEvent, CFunc<(UInt32) -> UInt32>(CPointer<Unit>()))
    }
    if (outPayload != 0u32) { wasmWriteU32(outPayload, payload) }
    return 0i32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_await_subtask(status: UInt32): Int32 {
    if ((status & 0xFu32) == CJW_P3_SUBTASK_RETURNED) { return 0i32 }
    var w = CjwP3Waiter()
    w.handle = status >> 4u32
    w.event = CJW_P3_EVENT_SUBTASK
    w.cancel = g_p3Ops.subtaskCancel
    w.ownsSubtask = 1u8
    let state = p3Await(w)
    return if (state == CJW_P3_SUBTASK_RETURNED) { 0i32 } else { 1i32 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_subtask_cancel(subtask: UInt32): UInt32 {
    if (CPointer<Unit>(g_p3Ops.subtaskCancel).isNull()) { return CJW_P3_CANCELLED }
    let state = unsafe { g_p3Ops.subtaskCancel(subtask) }
    if (state == CJW_P3_BLOCKED) {
        var w = CjwP3Waiter()
        w.handle = subtask
        w.event = CJW_P3_EVENT_SUBTASK
        w.ownsSubtask = 1u8
        return p3Await(w)
    }
    if (!CPointer<Unit>(g_p3Ops.subtaskDrop).isNull()) {
        unsafe { g_p3Ops.subtaskDrop(subtask) }
    }
    return state
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_sleep_ns(ns: UInt64): Int32 {
    if (CPointer<Unit>(g_p3Ops.monotonicWaitFor).isNull()) { return 0i32 }
    return unsafe { cjw_wasip3_await_subtask(g_p3Ops.monotonicWaitFor(ns)) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3WaitWordThunk(data: CPointer<Unit>): Unit {
    let wp = CPointer<CjwP3WordWait>(data)
    var wv = unsafe { wp.read(0) }
    let timed = wv.ns >= 0i64 && wv.ns != 0x7FFFFFFFFFFFFFFFi64
    let deadline = if (timed) {
        let now0 = unsafe { cjw_wasip3_monotonic_now() }
        let delta = UInt64(wv.ns)
        if (delta > 0xFFFFFFFFFFFFFFFFu64 - now0) {
            0xFFFFFFFFFFFFFFFFu64
        } else {
            now0 + delta
        }
    } else {
        0u64
    }
    while (true) {
        let changed = wasmAtomicLoadU32(wv.wordAddr, CJW_MEM_SEQ_CST) != wv.expected
        wv.changed = if (changed) { 1u8 } else { 0u8 }
        unsafe { wp.write(0, wv) }
        if (changed) { return }
        let now = if (timed) { unsafe { cjw_wasip3_monotonic_now() } } else { 0u64 }
        if (timed && now >= deadline) { return }
        if (p3Step()) { continue }
        if (timed) {
            let _ = unsafe { cjw_wasip3_sleep_ns(deadline - now) }
        } else {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
            return
        }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3LeaveWordThunk(data: CPointer<Unit>, _: Bool): Unit {
    g_p3WordWaits = unsafe { CPointer<CjwP3WordWait>(data).read(0).next }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_wait_word(wordAddr: UInt32, expected: UInt32, ns: Int64): Bool {
    var w = CjwP3WordWait()
    w.next = g_p3WordWaits
    w.wordAddr = wordAddr
    w.expected = expected
    w.ns = ns
    g_p3WordWaits = UInt32(unsafe { CPointer<CjwP3WordWait>(inout w).toUIntNative() })
    unsafe { cjw_call_with_cleanup(p3WaitWordThunk, CPointer<Unit>(inout w), p3LeaveWordThunk) }
    return w.changed != 0u8
}

@C
struct CjwP3FiberCall {
    var call: CFunc<(CPointer<Unit>) -> Unit> = CFunc<(CPointer<Unit>) -> Unit>(CPointer<Unit>())
    var arg: CPointer<Unit> = CPointer<Unit>()
    var hostCtx: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3InvokeFiberThunk(data: CPointer<Unit>): Unit {
    let fc = unsafe { CPointer<CjwP3FiberCall>(data).read(0) }
    unsafe { fc.call(fc.arg) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3LeaveFiberThunk(data: CPointer<Unit>, unwinding: Bool): Unit {
    let exc = wasmReadU32(unsafe { cjw_context() } + CJW_CTX_IN_FLIGHT_EXC_OFF)
    if (unwinding && exc != 0u32) {
        let host = unsafe { CPointer<CjwP3FiberCall>(data).read(0).hostCtx }
        wasmWriteU32(host + CJW_CTX_IN_FLIGHT_EXC_OFF, exc)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3FiberBodyThunk(_: UInt32, data: CPointer<Unit>): Unit {
    unsafe { cjw_call_with_cleanup(p3InvokeFiberThunk, data, p3LeaveFiberThunk) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_run_fiber(call: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    var fc = CjwP3FiberCall()
    fc.call = call
    fc.arg = arg
    fc.hostCtx = unsafe { cjw_context() }
    unsafe { cjw_jspi_entry(p3FiberBodyThunk, CPointer<Unit>(inout fc)) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_finish_main(rc: Int32): Bool {
    if (g_p3InsideRun != 0u8) { g_p3MainResult = rc }
    return g_p3InsideRun != 0u8
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3RunMainThunk(_: CPointer<Unit>): Unit {
    let rc = unsafe { __main_argc_argv(g_argc, g_argv) }
    if (rc != 0i32) { g_p3MainResult = rc }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_run(): Int32 {
    if (g_hasWasmCtorsHook != 0u8) {
        unsafe { g_wasmCtorsHook() }
    }
    let ctxAddr = unsafe { cjw_context() }
    wasmWriteU8(ctxAddr + CJW_CTX_CARRIER_OFF, 1u8)
    g_p3InsideRun = 1u8
    unsafe { cjw_wasip3_run_fiber(p3RunMainThunk, CPointer<Unit>()) }
    if (g_p3WaitSet != 0u32 && !CPointer<Unit>(g_p3Ops.wsDrop).isNull()) {
        unsafe { g_p3Ops.wsDrop(g_p3WaitSet) }
    }
    g_p3WaitSet = 0u32
    if (!CPointer<Unit>(g_p3Ops.taskReturnRun).isNull()) {
        unsafe { g_p3Ops.taskReturnRun(if (g_p3MainResult == 0i32) { 0i32 } else { 1i32 }) }
    }
    return CJW_P3_CB_EXIT
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_callback(_: Int32, _: Int32, _: Int32): Int32 {
    cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
    return CJW_P3_CB_EXIT
}

// ---- Component Model Canonical ABI Reallocator (`cabi_realloc`) --------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cabi_realloc(oldPtr: UInt32, oldSize: UInt32, align: UInt32, newSize: UInt32): UInt32 {
    if (align == 0u32 || (align & (align - 1u32)) != 0u32) {
        cjwTrapNow()
        return 0u32
    }
    if (newSize == 0u32) {
        if (oldSize != 0u32 && oldPtr != 0u32) {
            unsafe { free(CPointer<Unit>(wasmMemPtr(oldPtr))) }
        }
        return align
    }
    let unit = if (align < 4u32) { 4u32 } else { align }
    if (newSize > 0xFFFFFFFFu32 - (unit - 1u32)) {
        cjwTrapNow()
        return 0u32
    }
    let allocSize = (newSize + unit - 1u32) & (!(unit - 1u32))
    let p = unsafe { aligned_alloc(UIntNative(unit), UIntNative(allocSize)) }
    if (p.isNull()) {
        cjwTrapNow()
        return 0u32
    }
    if (oldSize != 0u32 && oldPtr != 0u32) {
        let copyLen = if (oldSize < newSize) { oldSize } else { newSize }
        unsafe {
            let _ = memcpy(p, CPointer<Unit>(wasmMemPtr(oldPtr)), UIntNative(copyLen))
            free(CPointer<Unit>(wasmMemPtr(oldPtr)))
        }
    }
    return UInt32(p.toUIntNative())
}

// ---- Stream<UInt8> & Future<UInt32> Channels (CjWasmWasip3Channels.c) --------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3SplitPair(pair: UInt64, outRx: UInt32, outTx: UInt32): Unit {
    let rx = UInt32(pair & 0xFFFFFFFFu64)
    let tx = UInt32(pair >> 32u64)
    if (outRx != 0u32) { wasmWriteU32(outRx, rx) }
    if (outTx != 0u32) { wasmWriteU32(outTx, tx) }
    unsafe { cjw_wasip3_track_pair(rx, tx) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func p3Finish(result: UInt32, handle: UInt32, event: UInt32, cancel: CFunc<(UInt32) -> UInt32>): UInt32 {
    if (result == CJW_P3_BLOCKED) {
        return unsafe { cjw_wasip3_await_operation(handle, event, cancel) }
    }
    return result
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_stream_u8_new(outRx: UInt32, outTx: UInt32): Unit {
    let pair = if (!CPointer<Unit>(g_p3Ops.streamU8New).isNull()) {
        unsafe { g_p3Ops.streamU8New() }
    } else {
        0u64
    }
    p3SplitPair(pair, outRx, outTx)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_stream_u8_read(rx: UInt32, dst: UInt32, len: UInt32, outState: UInt32): Int64 {
    let clamped = if (len < CJW_P3_MAX_TRANSFER) { len } else { CJW_P3_MAX_TRANSFER }
    let raw = if (!CPointer<Unit>(g_p3Ops.streamU8Read).isNull()) {
        unsafe { g_p3Ops.streamU8Read(rx, dst, clamped) }
    } else {
        CJW_P3_DROPPED
    }
    let result = p3Finish(raw, rx, CJW_P3_EVENT_STREAM_READ, g_p3Ops.streamU8CancelRead)
    if (outState != 0u32) { wasmWriteU32(outState, result & 0xFu32) }
    return Int64(result >> 4u32)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_stream_u8_write_all(tx: UInt32, src: UInt32, len: UInt32, outState: UInt32): Int64 {
    var done: UInt32 = 0u32
    var state: UInt32 = CJW_P3_COMPLETED
    while (done < len && state == CJW_P3_COMPLETED) {
        let rem = len - done
        let clamped = if (rem < CJW_P3_MAX_TRANSFER) { rem } else { CJW_P3_MAX_TRANSFER }
        let raw = if (!CPointer<Unit>(g_p3Ops.streamU8Write).isNull()) {
            unsafe { g_p3Ops.streamU8Write(tx, src + done, clamped) }
        } else {
            CJW_P3_DROPPED
        }
        let result = p3Finish(raw, tx, CJW_P3_EVENT_STREAM_WRITE, g_p3Ops.streamU8CancelWrite)
        state = result & 0xFu32
        done += result >> 4u32
    }
    if (outState != 0u32) { wasmWriteU32(outState, state) }
    return Int64(done)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_stream_u8_close_readable(rx: UInt32): Unit {
    unsafe { cjw_wasip3_release_end(rx) }
    if (!CPointer<Unit>(g_p3Ops.streamU8DropReadable).isNull()) {
        unsafe { g_p3Ops.streamU8DropReadable(rx) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_stream_u8_close_writable(tx: UInt32): Unit {
    unsafe { cjw_wasip3_release_end(tx) }
    if (!CPointer<Unit>(g_p3Ops.streamU8DropWritable).isNull()) {
        unsafe { g_p3Ops.streamU8DropWritable(tx) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_future_u32_new(outRx: UInt32, outTx: UInt32): Unit {
    let pair = if (!CPointer<Unit>(g_p3Ops.futureU32New).isNull()) {
        unsafe { g_p3Ops.futureU32New() }
    } else {
        0u64
    }
    p3SplitPair(pair, outRx, outTx)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_future_u32_read(rx: UInt32, outValue: UInt32): Int32 {
    let raw = if (!CPointer<Unit>(g_p3Ops.futureU32Read).isNull()) {
        unsafe { g_p3Ops.futureU32Read(rx, outValue) }
    } else {
        CJW_P3_DROPPED
    }
    let result = p3Finish(raw, rx, CJW_P3_EVENT_FUTURE_READ, g_p3Ops.futureU32CancelRead)
    return Int32(result & 0xFu32)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_future_u32_write(tx: UInt32, value: UInt32): Int32 {
    var slot: UInt32 = value
    let slotAddr = UInt32(unsafe { CPointer<UInt32>(inout slot).toUIntNative() })
    let raw = if (!CPointer<Unit>(g_p3Ops.futureU32Write).isNull()) {
        unsafe { g_p3Ops.futureU32Write(tx, slotAddr) }
    } else {
        CJW_P3_DROPPED
    }
    let result = p3Finish(raw, tx, CJW_P3_EVENT_FUTURE_WRITE, g_p3Ops.futureU32CancelWrite)
    return Int32(result & 0xFu32)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_future_u32_close_readable(rx: UInt32): Unit {
    unsafe { cjw_wasip3_release_end(rx) }
    if (!CPointer<Unit>(g_p3Ops.futureU32DropReadable).isNull()) {
        unsafe { g_p3Ops.futureU32DropReadable(rx) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wasip3_future_u32_close_writable(tx: UInt32): Unit {
    unsafe { cjw_wasip3_release_end(tx) }
    if (!CPointer<Unit>(g_p3Ops.futureU32DropWritable).isNull()) {
        unsafe { g_p3Ops.futureU32DropWritable(tx) }
    }
}
