// Linked only by run_darwin_kqueue.sh. Exercise the actual Darwin PAL,
// scheduler and waiter CAS operations with a recording libSystem boundary.
package rt_sched

import rt_sys.{
    DarwinKevent, KernelTimespec, VMEM_MADV_FREE, DARWIN_SIGBUS, DARWIN_SIGUSR1, DARWIN_SIGUSR2,
    sysDarwinUcontextGetPc, sysDarwinUcontextGetFp, sysDarwinUcontextGetSp,
    sysDarwinUcontextGetTlsReg, sysDarwinUcontextGetFaultAddr, sysDarwinUcontextGetLr
}
import rt_mem.{rawReadU32, rawReadU64, rawWriteU32, rawWriteU64, rawMemZero}

var calls = 0i32
var changeCount = 0i32
var lastChange = VArray<UInt64, $8>(repeat: 0u64)
var batch = 0u64
var batchSize = 0i32
var waitNs = -1i64
var safeDepth = 0i32
var failure = 0i32
var eventIdent = 41u64
var eventTag = 0u64
var eventBits = 0u32
var failNext = 0i32
var mockErrno = 0i32

@C
func kqueue(): Int32 { return 37i32 }

@C
func cj_darwin_fcntl(fd: Int32, cmd: Int32, arg: Int32): Int32 {
    if (fd != 37i32 || cmd != 2i32 || arg != 1i32) { failure = 1i32 }
    return 0i32
}

@C
func testErrno(): CPointer<Int32> { return unsafe { CPointer<Int32>(inout mockErrno) } }

@C
func testSafeHook(op: UInt64, token: UInt64, _: UInt64): UInt64 {
    if (op == MN_ENTER_SAFE) {
        safeDepth += 1i32
        return 17u64
    }
    if (op != MN_LEAVE_SAFE || token != 17u64) { failure = 2i32 }
    safeDepth -= 1i32
    return 0u64
}

@C
@OverflowWrapping
func kevent(kq: Int32, changes: CPointer<DarwinKevent>, nc: Int32,
    events: CPointer<DarwinKevent>, cap: Int32, timeout: CPointer<KernelTimespec>): Int32 {
    calls += 1i32
    if (kq != 37i32) { failure = 3i32 }
    if (failNext != 0i32) {
        mockErrno = failNext
        failNext = 0i32
        return -1i32
    }
    changeCount = nc
    if (nc != 0i32) {
        if (nc > 2i32 || !events.isNull() || cap != 0i32 || !timeout.isNull()) { failure = 4i32 }
        var i = 0i64
        while (i < Int64(nc) * 4) {
            lastChange[i] = unsafe { (CPointer<UInt64>(changes) + i).read() }
            i += 1
        }
        return 0i32
    }
    if (safeDepth != 1i32 || !changes.isNull() || cap <= 0i32) { failure = 5i32 }
    waitNs = -1
    if (!timeout.isNull()) {
        let ts = unsafe { timeout.read() }
        waitNs = ts.tvSec * 1000000000 + ts.tvNsec
    }
    batch = UInt64(events.toUIntNative())
    batchSize = cap
    rawMemZero(batch, UInt64(cap) * 32u64)
    // Put the event at the very end so the dispatch stride and cap matter.
    let last = batch + UInt64(cap - 1i32) * 32u64
    rawWriteU64(last, eventIdent)
    rawWriteU32(last + 8u64, eventBits)
    rawWriteU64(last + 24u64, eventTag)
    return cap
}

@OverflowWrapping
func checkContext(): Bool {
    var uc = VArray<UInt64, $7>(repeat: 0u64)
    var mc = VArray<UInt64, $36>(repeat: 0u64)
    let ctx = UInt64(unsafe { CPointer<UInt64>(inout uc).toUIntNative() })
    uc[6] = UInt64(unsafe { CPointer<UInt64>(inout mc).toUIntNative() })
    var i = 0i64
    while (i < 36) {
        mc[i] = 1000u64 + UInt64(i) * 8u64
        i += 1
    }
    return checkRegisters(ctx) && SIG_NSIG == 32i32 && DARWIN_SIGBUS == 10i32 &&
        DARWIN_SIGUSR1 == 30i32 && DARWIN_SIGUSR2 == 31i32 && SIGACT_OFF_FLAGS == 12u64 &&
        SIGSET_BYTES == 4u64 && SIGACT_SIZE == 16u64 && CJ_SIGACT_SIZE == 24u64
}

@When[arch == "aarch64"]
func checkRegisters(ctx: UInt64): Bool {
    return sysDarwinUcontextGetPc(ctx) == 1272u64 && sysDarwinUcontextGetFp(ctx) == 1248u64 &&
        sysDarwinUcontextGetSp(ctx) == 1264u64 && sysDarwinUcontextGetTlsReg(ctx) == 1240u64 &&
        sysDarwinUcontextGetLr(ctx) == 1256u64 && sysDarwinUcontextGetFaultAddr(ctx) == 1000u64
}

@When[arch == "x86_64"]
func checkRegisters(ctx: UInt64): Bool {
    return sysDarwinUcontextGetPc(ctx) == 1144u64 && sysDarwinUcontextGetFp(ctx) == 1064u64 &&
        sysDarwinUcontextGetSp(ctx) == 1072u64 && sysDarwinUcontextGetTlsReg(ctx) == 1136u64 &&
        sysDarwinUcontextGetLr(ctx) == 0u64 && sysDarwinUcontextGetFaultAddr(ctx) == 1008u64
}

@C
@OverflowWrapping
public func cjKqueueTest(): Int32 {
    if (!checkContext()) { return 10i32 }
    var ev = DarwinKevent()
    ev.ident = 0x123456789abcdef0u64
    ev.filter = -2i16
    ev.flags = 0xabcdu16
    ev.fflags = 0x4321abcdu32
    ev.data = -42
    ev.udata = 0xfedcba9876543210u64
    let ptr = unsafe { CPointer<DarwinKevent>(inout ev) }
    let a = UInt64(ptr.toUIntNative())
    if (UInt64(unsafe { (ptr + 1).toUIntNative() }) != a + 32u64 || POLL_EVENT_SIZE != 32u64 ||
        rawReadU64(a) != ev.ident || rawReadU64(a + 8u64) != 0x4321abcdabcdfffeu64 ||
        Int64(rawReadU64(a + 16u64)) != -42 || rawReadU64(a + 24u64) != ev.udata) { return 11i32 }

    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testSafeHook
    g_workerHook = UInt64(CPointer<Unit>(hook).toUIntNative())
    let np = schedLiveNetpollCreate()
    if (!pollCanBlock(np) || calls != 1i32 || changeCount != 1i32 ||
        lastChange[0] != KQ_WAKE_IDENT || lastChange[1] != 0x0021fff6u64 ||
        lastChange[2] != 0u64 || lastChange[3] != 0u64) { return 12i32 }
    let sch = allocScheduleStorage(1u32)
    rawWriteU64(sch + SCH_OFF_NP_FD, np)
    rawWriteU32(np + NP_CONSUMER, NP_BLOCKING)
    schedLiveNetpollBreak(sch)
    schedLiveNetpollBreak(sch)
    if (calls != 2i32 || lastChange[0] != KQ_WAKE_IDENT || lastChange[1] != 0x010000000024fff6u64 ||
        changeCount != 1i32 || rawReadU32(np + NP_BREAK_PENDING) != 1u32) { return 13i32 }
    rawWriteU32(np + NP_CONSUMER, 0u32)
    let cookie = 0x98765432000000a6u64
    if (schedLiveNetpollAdd(np, 41i32, cookie, 0x2005u32) != 0i32 || calls != 3i32 ||
        changeCount != 2i32 || lastChange[0] != 41u64 || lastChange[4] != 41u64 ||
        lastChange[1] != 0x0021ffffu64 || lastChange[5] != 0x0021fffeu64 ||
        lastChange[2] != 0u64 || lastChange[6] != 0u64 ||
        lastChange[3] != cookie || lastChange[7] != cookie) { return 14i32 }

    let pd = schedCalloc(PD_SIZE)
    let out = schedCalloc(4096u64)
    eventTag = pd
    eventBits = 0xffffu32
    if (schedLiveSchdpollAcquire(sch, out, 512u32, 1234i32) != 0i32 || batchSize != 256i32 ||
        batch != np + NP_EVENTS || waitNs != 1234000000 || safeDepth != 0i32 ||
        !schedSocketPollConsume(pd, 0i32) || schedSocketPollConsume(pd, 1i32)) { return 15i32 }
    eventBits = 0xfffeu32
    if (schedLiveSchdpollAcquire(sch, out, 2u32, 0i32) != 0i32 || batchSize != 1i32 ||
        waitNs != 0 || schedSocketPollConsume(pd, 0i32) || !schedSocketPollConsume(pd, 1i32) ||
        calls != 5i32) { return 16i32 }

    eventIdent = KQ_WAKE_IDENT
    eventBits = 0xfff6u32
    eventTag = 0u64
    if (schedLiveSchdpollAcquire(sch, out, 2u32, -1i32) != 0i32 ||
        rawReadU32(np + NP_BREAK_PENDING) != 0u32 || calls != 6i32) { return 21i32 }
    rawWriteU32(np + NP_CONSUMER, NP_BLOCKING)
    schedLiveNetpollBreak(sch)
    if (calls != 7i32 || lastChange[1] != 0x010000000024fff6u64) { return 22i32 }
    rawWriteU32(np + NP_CONSUMER, 0u32)
    eventIdent = 41u64
    eventTag = pd
    let reader = schedCalloc(CJT_TOTAL_ALLOC)
    let writer = schedCalloc(CJT_TOTAL_ALLOC)
    rawWriteU64(reader + CJT_OFF_SCHEDULE, sch)
    rawWriteU64(writer + CJT_OFF_SCHEDULE, sch)
    var cases: VArray<UInt32, $4> = [0x8000ffffu32, 0x8000fffeu32, 0x4000ffffu32, 0x4000fffeu32]
    var idx = 0i64
    while (idx < 4) {
        let bits = cases[idx]
        idx += 1
        eventBits = bits
        rawWriteU32(reader + CJT_OFF_STATE, CJTHREAD_STATE_PENDING)
        rawWriteU32(writer + CJT_OFF_STATE, CJTHREAD_STATE_PENDING)
        rawWriteU64(pd + PD_OFF_READ_W, reader)
        rawWriteU64(pd + PD_OFF_WRITE_W, writer)
        rawWriteU32(sch + SCH_WAITERS, 2u32)
        if (schedLiveSchdpollAcquire(sch, out, 4u32, -1i32) != 2i32 || waitNs != -1 ||
            rawReadU64(out) != reader || rawReadU64(out + 8u64) != writer ||
            rawReadU32(reader + CJT_OFF_STATE) != CJTHREAD_STATE_READY ||
            rawReadU32(writer + CJT_OFF_STATE) != CJTHREAD_STATE_READY ||
            rawReadU32(sch + SCH_WAITERS) != 0u32) { return 17i32 }
        if (schedLiveSchdpollAcquire(sch, out, 4u32, 0i32) != 0i32 ||
            !schedSocketPollConsume(pd, 0i32) || !schedSocketPollConsume(pd, 1i32)) { return 18i32 }
    }
    failNext = 4i32
    if (schedLiveSchdpollAcquire(sch, out, 512u32, 1i32) != 0i32 || safeDepth != 0i32) { return 19i32 }
    let before = calls
    if (schedLiveNetpollDel(np, 41i32) != 0i32 || calls != before + 1i32 || changeCount != 2i32 ||
        lastChange[1] != 0x0002ffffu64 || lastChange[5] != 0x0002fffeu64) { return 20i32 }
    failNext = 22i32
    if (schedLiveNetpollAdd(np, 41i32, cookie, 5u32) != 22i32 || calls != before + 3i32 ||
        changeCount != 1i32 || lastChange[1] != 0x0002ffffu64) { return 23i32 }
    // An event already copied out for an older incarnation must leave both
    // waiter slots untouched. A matching event releases its pin after dispatch.
    let dir = schedCalloc(8u64)
    let leaf = schedCalloc(42u64 * SCHDFD_ENTRY_BYTES)
    let entry = leaf + 41u64 * SCHDFD_ENTRY_BYTES + SCHDFD_POLL_OFF
    rawWriteU64(np + NP_DIRECTORY, dir)
    rawWriteU64(dir, leaf)
    rawWriteU64(entry + PD_COOKIE, cookie)
    eventTag = cookie - (1u64 << 32u64)
    eventBits = 0x8000ffffu32
    if (schedLiveSchdpollAcquire(sch, out, 2u32, 0i32) != 0i32 ||
        schedSocketPollConsume(entry, 0i32) || schedSocketPollConsume(entry, 1i32)) { return 24i32 }
    eventTag = cookie
    if (schedLiveSchdpollAcquire(sch, out, 2u32, 0i32) != 0i32 ||
        !schedSocketPollConsume(entry, 0i32) || !schedSocketPollConsume(entry, 1i32) ||
        rawReadU64(entry + PD_COOKIE) != cookie) { return 25i32 }
    schedFree(leaf)
    schedFree(dir)
    let mgr = ensureMgr()
    let shard = inventoryShard(mgr, (reader / SLOT_BYTES) % CJT_SHARDS)
    let list = shard + SHARD_LIST
    allCJThreadAdd(reader)
    if (inventoryShard(mgr, 0u64) != mgr + MGR_SHARDS_BASE || rawReadU64(list + 8u64) != reader + CJT_OFF_ALL_PREV ||
        rawReadU64(reader + CJT_OFF_ALL_NEXT) != list) { return 26i32 }
    allCJThreadRemove(reader)
    if (rawReadU64(list + 8u64) != list || SLAB_FLAGS != 0x1002i32 || VMEM_MADV_FREE != 5i32) { return 27i32 }
    schedFree(reader)
    schedFree(writer)
    schedFree(pd)
    schedFree(out)
    freeScheduleStorage(sch)
    schedFree(np)
    return failure
}
