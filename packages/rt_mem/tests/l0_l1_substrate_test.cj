// Comprehensive Executable Unit Test Suite for `cjcj-runtime` L0/L1 Bare-Metal Substrate
// (`rt_asm`, `rt_sys`, `rt_mem`)
//
// Exercises:
//   1. `rt_asm`: raw `cj_sys_syscall6` (`getpid`, `gettid`, negative `-EBADF` errno),
//      `%fs:0` TLS base + TCB self-pointer invariant, `rdtsc`/`pause`, `cj_stack_pivot_call`
//      onto a `PROT_NONE`-guarded `mmap` stack verifying live `%rsp`, 10-switch cooperative
//      `cj_ctx_init` + `cj_ctx_swap` fiber ping-pong, and `cj_safepoint_poll_trampoline`
//      full-register frame inspection & root healing.
//   2. `rt_sys`: `vmemReserve`/`vmemCommitReserved`/`vmemGuardPages`, `MADV_DONTNEED` physical
//      page zeroing, `memfd_create` + `fallocate` dual-address virtual multi-mapping (ZGC
//      colored-pointer backing proof), `epoll_create1`/`epoll_ctl`/`epoll_pwait` across 2
//      simultaneous `eventfd`s verifying the 12-byte x86_64 `EpollEventX64` stride, and
//      `CLOCK_MONOTONIC` + `nanosleep`.
//   3. `rt_mem`: `RawAddr`/`RawPtr<T>`, overlap-safe `rawMemMove`/`rawMemCopy`/`rawMemZero`,
//      32/64-bit hardware lock-free atomics, ZGC-style `IntrusiveList` + `MmapSlabAllocator`
//      + `MmapBumpArena`, 4-worker × 25,000 contended `SpinLock` (4B), `TicketLock` (8B),
//      and `FutexMutex` (4B `SYS_futex` kernel wait/wake), and Stage-C `StoreBarrierBufferClean`
//      byte-exact `current@+512` offset proof.

import rt_asm.*
import rt_sys.*
import rt_mem.*

// =============================================================================
// Bare-Metal `@C` Callbacks for `rt_asm` Stack Pivot, Fiber Swap & Safepoint Stub
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@C
func stackPivotProbeEntry(expectedLow: UInt64, expectedHigh: UInt64): UInt64 {
    let liveSp = asmReadSp()
    if (liveSp < expectedLow || liveSp >= expectedHigh) {
        return 0u64
    }
    // Exercise pivoted stack memory directly via local VArray (constant indices avoid bounds-throw stub)
    var localWords: VArray<UInt64, $8> = [11u64, 22u64, 33u64, 44u64, 55u64, 66u64, 77u64, 88u64]
    let sum = localWords[0] + localWords[1] + localWords[2] + localWords[3] +
              localWords[4] + localWords[5] + localWords[6] + localWords[7]
    if (sum != 396u64) {
        return 1u64
    }
    return liveSp
}

@C
struct FiberPingPongState {
    public var mainCtx: CjContextX64 = CjContextX64()
    public var fiberCtx: CjContextX64 = CjContextX64()
    public var step: UInt64 = 0u64
    public var accum: UInt64 = 0u64
    public var fiberSpSample: UInt64 = 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@C
func fiberPingPongEntry(stateAddr: UInt64): Unit {
    let stPtr = RawPtr<FiberPingPongState>.fromAddr(stateAddr).ptr
    let mainCtxPtr = CPointer<CjContextX64>(stPtr)
    let fiberCtxPtr = CPointer<CjContextX64>(RawAddr.make(stateAddr + UInt64(sizeOf<CjContextX64>())).toBytePtr())

    var round: UInt64 = 0u64
    while (round < 5u64) {
        var st = unsafe { stPtr.read() }
        st.step = st.step + 1u64
        st.accum = st.accum * 10u64 + st.step
        st.fiberSpSample = asmReadSp()
        unsafe { stPtr.write(st) }

        // Yield back to main context; resumes here on next swap!
        asmCtxSwap(fiberCtxPtr, mainCtxPtr)
        round = round + 1u64
    }
}

// Global off-heap slot for safepoint callback verification (allocated via mmap before test)
var g_safepointProbeStateAddr: UInt64 = 0u64

@C
struct SafepointProbeRecord {
    public var hits: UInt64 = 0u64
    public var capturedFrameAddr: UInt64 = 0u64
    public var capturedTlsReg: UInt64 = 0u64
    public var capturedRbp: UInt64 = 0u64
    public var simulatedRootSlot: UInt64 = 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@C
func safepointHandlerProbe(framePtr: CPointer<CjSafepointFrameX64>, tlsReg: UInt64): Unit {
    let addr = g_safepointProbeStateAddr
    if (addr == 0u64) {
        return
    }
    let recPtr = RawPtr<SafepointProbeRecord>.fromAddr(addr).ptr
    var rec = unsafe { recPtr.read() }
    rec.hits = rec.hits + 1u64
    rec.capturedFrameAddr = UInt64(framePtr.toUIntNative())
    rec.capturedTlsReg = tlsReg
    rec.capturedRbp = unsafe { framePtr.read().rbp }
    // Simulate ZGC root self-healing: remap low-16-bit bad color 0x0100 -> remapped 0x1000
    if ((rec.simulatedRootSlot & 0xFFFFu64) == 0x0100u64) {
        rec.simulatedRootSlot = (rec.simulatedRootSlot & (!0xFFFFu64)) | 0x1000u64
    }
    unsafe { recPtr.write(rec) }
}

// =============================================================================
// Test Suite Helpers
// =============================================================================

func assertCond(ok: Bool, label: String): Bool {
    if (!ok) {
        println("[FAIL] ${label}")
        return false
    }
    return true
}

// 1. Test `rt_asm` raw syscall6, TLS `%fs:0`, `rdtsc`, stack pivot, fiber swap & safepoint stub
func testRtAsmSubstrate(): Bool {
    // 1a. Raw kernel syscalls + negative `-errno` decoding
    let pid = sysGetPid()
    let tid = sysGetTid()
    if (!assertCond(pid > 0i32 && tid > 0i32, "sysGetPid/sysGetTid > 0")) {
        return false
    }
    let badClose = sysClose(-1i32)
    if (!assertCond(badClose.isErr() && badClose.errno() == SYS_EBADF, "sysClose(-1) == -EBADF(9)")) {
        return false
    }

    // 1b. `%fs:0` TLS base + x86_64 ELF TCB self-pointer invariant (`*(%fs:0) == %fs:0`)
    let tlsBase = sysTlsBase()
    let tcbSelf = sysTlsReadSlotU64(0)
    if (!assertCond(tlsBase != 0u64 && (tlsBase & 7u64) == 0u64 && tcbSelf == tlsBase,
        "x86_64 %fs:0 TLS base non-null & TCB self-pointer invariant")) {
        return false
    }

    // 1c. Monotonic `rdtsc` + `pause`
    let t0 = sysCpuTicks()
    var p = 0
    while (p < 64) {
        cpuPause()
        p = p + 1
    }
    let t1 = sysCpuTicks()
    if (!assertCond(t1 > t0, "cj_cpu_ticks (rdtsc) strictly increasing")) {
        return false
    }

    // 1d. `cj_stack_pivot_call` onto 64 KiB `mmap` region with 4 KiB `PROT_NONE` guard page
    let regionBytes: UInt64 = 65536u64
    let regionBase = vmemReserve(0u64, regionBytes)
    if (!assertCond(regionBase != 0u64, "vmemReserve 64 KiB for stack pivot")) {
        return false
    }
    let guardOk = vmemGuardPages(regionBase, 4096u64)
    let commitOk = vmemCommitReserved(regionBase + 4096u64, regionBytes - 4096u64)
    if (!assertCond(guardOk && commitOk, "vmemGuardPages + vmemCommitReserved")) {
        let _ = vmemRelease(regionBase, regionBytes)
        return false
    }
    let callerSpBefore = asmReadSp()
    let usableLo = regionBase + 4096u64
    let usableHi = regionBase + regionBytes
    let pivotedSp = asmStackPivotCall(usableHi, stackPivotProbeEntry, usableLo, usableHi)
    let callerSpAfter = asmReadSp()
    let _ = vmemRelease(regionBase, regionBytes)
    if (!assertCond(pivotedSp >= usableLo && pivotedSp < usableHi,
        "cj_stack_pivot_call ran inside [usableLo, usableHi)")) {
        return false
    }
    if (!assertCond(callerSpBefore == callerSpAfter, "cj_stack_pivot_call restored exact caller %rsp")) {
        return false
    }

    // 1e. Cooperative M:N `cj_ctx_init` + `cj_ctx_swap` 10-switch fiber ping-pong
    if (!assertCond(UInt64(sizeOf<CjContextX64>()) == 80u64 && UInt64(sizeOf<CjContextA64>()) == 192u64,
        "CjContextX64==80B & CjContextA64==192B ABI sizes")) {
        return false
    }
    let fiberStack = vmemCommitAnon(65536u64)
    let statePage = vmemCommitAnon(4096u64)
    if (!assertCond(fiberStack != 0u64 && statePage != 0u64, "mmap fiber stack & state")) {
        return false
    }
    let stPtr = RawPtr<FiberPingPongState>.fromAddr(statePage).ptr
    unsafe { stPtr.write(FiberPingPongState()) }
    let mainCtxPtr = CPointer<CjContextX64>(stPtr)
    let fiberCtxPtr = CPointer<CjContextX64>(
        RawAddr.make(statePage + UInt64(sizeOf<CjContextX64>())).toBytePtr())
    asmCtxInit(fiberCtxPtr, fiberStack + 65536u64, fiberPingPongEntry, statePage)

    var r: UInt64 = 0u64
    while (r < 5u64) {
        asmCtxSwap(mainCtxPtr, fiberCtxPtr)
        var st = unsafe { stPtr.read() }
        st.step = st.step + 1u64
        st.accum = st.accum * 10u64 + st.step
        unsafe { stPtr.write(st) }
        r = r + 1u64
    }
    let finalSt = unsafe { stPtr.read() }
    let fiberSpOk = finalSt.fiberSpSample >= fiberStack && finalSt.fiberSpSample < (fiberStack + 65536u64)
    let _ = vmemRelease(fiberStack, 65536u64)
    let _ = vmemRelease(statePage, 4096u64)
    // Steps 1..10 folded via `accum = accum * 10 + step`:
    // 1 -> 12 -> 123 -> 1234 -> 12345 -> 123456 -> 1234567 -> 12345678 -> 123456789 -> 1234567900
    if (!assertCond(finalSt.step == 10u64 && finalSt.accum == 1234567900u64 && fiberSpOk,
        "cj_ctx_swap 10-way ping-pong sequence & stack isolation")) {
        return false
    }

    // 1f. `cj_safepoint_poll_trampoline` full-register preservation & simulated ZGC root healing
    if (!assertCond(UInt64(sizeOf<CjSafepointFrameX64>()) == 384u64, "CjSafepointFrameX64 == 384B")) {
        return false
    }
    let spProbePage = vmemCommitAnon(4096u64)
    g_safepointProbeStateAddr = spProbePage
    let recPtr = RawPtr<SafepointProbeRecord>.fromAddr(spProbePage).ptr
    var initRec = SafepointProbeRecord()
    initRec.simulatedRootSlot = 0x0000_7F00_1234_0100u64 // unhealed color 0x0100
    unsafe { recPtr.write(initRec) }

    asmSetSafepointHandler(safepointHandlerProbe)
    asmTriggerSafepointPoll()
    let afterRec = unsafe { recPtr.read() }
    g_safepointProbeStateAddr = 0u64
    let _ = vmemRelease(spProbePage, 4096u64)
    if (!assertCond(afterRec.hits == 1u64 &&
        (afterRec.capturedFrameAddr & 15u64) == 0u64 &&
        afterRec.capturedRbp != 0u64 &&
        afterRec.simulatedRootSlot == 0x0000_7F00_1234_1000u64,
        "cj_safepoint_poll_trampoline 16B-aligned frame & root healing")) {
        return false
    }

    println("[PASS] rt_asm (<300 LOC/arch: syscall6, %fs:0 TLS, rdtsc, stack pivot, cj_ctx_swap, safepoint stub)")
    return true
}

// 2. Test `rt_sys` `mmap`/`madvise(MADV_DONTNEED)`, `memfd` dual-view multi-mapping, 12B `epoll`, monotonic clock
func testRtSysSubstrate(): Bool {
    // 2a. `vmemCommitAnon` + `MADV_DONTNEED` physical page discard proof
    let page = vmemCommitAnon(16384u64)
    if (!assertCond(page != 0u64, "vmemCommitAnon 16 KiB")) {
        return false
    }
    let wordPtr = RawAddr.make(page).toU64Ptr()
    unsafe { wordPtr.write(0xDEAD_BEEF_CAFE_BABEu64) }
    let beforeDiscard = unsafe { wordPtr.read() }
    let discardOk = vmemDiscardPages(page, 16384u64)
    let afterDiscard = unsafe { wordPtr.read() }
    let _ = vmemRelease(page, 16384u64)
    if (!assertCond(beforeDiscard == 0xDEAD_BEEF_CAFE_BABEu64 && discardOk && afterDiscard == 0u64,
        "MADV_DONTNEED discarded dirty physical page back to zero")) {
        return false
    }

    // 2b. `sysMemfdCreate` + `sysFallocate` + dual virtual view multi-mapping (ZGC colored-pointer substrate)
    let scratchPage = vmemCommitAnon(4096u64)
    let namePtr = RawAddr.make(scratchPage).toBytePtr()
    // "cj_zgc\0"
    unsafe {
        namePtr.write(0, 99u8); namePtr.write(1, 106u8); namePtr.write(2, 95u8)
        namePtr.write(3, 122u8); namePtr.write(4, 103u8); namePtr.write(5, 99u8); namePtr.write(6, 0u8)
    }
    let mfdRes = sysMemfdCreate(namePtr, VMEM_MFD_CLOEXEC)
    if (!assertCond(mfdRes.isOk(), "sysMemfdCreate")) {
        let _ = vmemRelease(scratchPage, 4096u64)
        return false
    }
    let mfd = mfdRes.valI32()
    let fallocRes = sysFallocate(mfd, 0i32, 0u64, 4096u64)
    let viewA = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_SHARED, mfd, 0u64)
    let viewB = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_SHARED, mfd, 0u64)
    var multiMapOk = false
    if (fallocRes.isOk() && viewA.isOk() && viewB.isOk() && viewA.valU64() != viewB.valU64()) {
        let ptrA = RawAddr.make(viewA.valU64()).toU64Ptr()
        let ptrB = RawAddr.make(viewB.valU64()).toU64Ptr()
        unsafe { ptrA.write(0x1357_2468_ACE0_BDF1u64) }
        multiMapOk = unsafe { ptrB.read() } == 0x1357_2468_ACE0_BDF1u64
        let _ = sysMunmap(viewA.valU64(), 4096u64)
        let _ = sysMunmap(viewB.valU64(), 4096u64)
    }
    let _ = sysClose(mfd)
    if (!assertCond(multiMapOk, "memfd_create dual virtual view multi-mapping coherence")) {
        let _ = vmemRelease(scratchPage, 4096u64)
        return false
    }

    // 2c. 12-byte packed x86_64 `EpollEventX64` across 2 simultaneous `eventfd`s (proving index-1 stride!)
    if (!assertCond(UInt64(sizeOf<EpollEventX64>()) == 12u64 && UInt64(sizeOf<EpollEventA64>()) == 16u64,
        "EpollEventX64==12B & EpollEventA64==16B kernel ABI sizes")) {
        let _ = vmemRelease(scratchPage, 4096u64)
        return false
    }
    let epRes = sysEpollCreate1(EPOLL_CLOEXEC)
    let efd1Res = sysEventfd2(0u32, EFD_NONBLOCK | EFD_CLOEXEC)
    let efd2Res = sysEventfd2(0u32, EFD_NONBLOCK | EFD_CLOEXEC)
    if (!assertCond(epRes.isOk() && efd1Res.isOk() && efd2Res.isOk(), "epoll_create1 + 2x eventfd2")) {
        let _ = vmemRelease(scratchPage, 4096u64)
        return false
    }
    let epfd = epRes.valI32()
    let efd1 = efd1Res.valI32()
    let efd2 = efd2Res.valI32()

    let cookie1: UInt64 = 0x1111_2222_3333_4444u64
    let cookie2: UInt64 = 0x9999_AAAA_BBBB_CCCCu64
    let ctlEvPtr = CPointer<EpollEventX64>(RawAddr.make(scratchPage).toBytePtr())
    unsafe { ctlEvPtr.write(EpollEventX64.make(EPOLLIN | EPOLLET, cookie1)) }
    let ctl1 = sysEpollCtlX64(epfd, EPOLL_CTL_ADD, efd1, ctlEvPtr)
    unsafe { ctlEvPtr.write(EpollEventX64.make(EPOLLIN | EPOLLET, cookie2)) }
    let ctl2 = sysEpollCtlX64(epfd, EPOLL_CTL_ADD, efd2, ctlEvPtr)

    let counterPtr = RawAddr.make(scratchPage + 128u64).toU64Ptr()
    unsafe { counterPtr.write(1u64) }
    let w1 = sysWrite(efd1, CPointer<UInt8>(counterPtr), 8u64)
    let w2 = sysWrite(efd2, CPointer<UInt8>(counterPtr), 8u64)

    let outEventsPtr = CPointer<EpollEventX64>(RawAddr.make(scratchPage + 256u64).toBytePtr())
    let waitRes = sysEpollPwaitX64(epfd, outEventsPtr, 4i32, 100i32)
    let ev0 = unsafe { outEventsPtr.read(0) }
    let ev1 = unsafe { outEventsPtr.read(1) }
    let d0 = ev0.dataU64()
    let d1 = ev1.dataU64()
    let bothCookiesMatch = (d0 == cookie1 && d1 == cookie2) || (d0 == cookie2 && d1 == cookie1)

    let _ = sysClose(efd1)
    let _ = sysClose(efd2)
    let _ = sysClose(epfd)
    if (!assertCond(ctl1.isOk() && ctl2.isOk() && w1.raw == 8 && w2.raw == 8 &&
        waitRes.raw == 2 && bothCookiesMatch,
        "epoll_pwait returned 2 events with intact 64-bit cookies at 12B stride")) {
        let _ = vmemRelease(scratchPage, 4096u64)
        return false
    }

    // 2d. `CLOCK_MONOTONIC` + `nanosleep`
    let tsScratch = CPointer<KernelTimespec>(RawAddr.make(scratchPage + 512u64).toBytePtr())
    let sleepReq = CPointer<KernelTimespec>(RawAddr.make(scratchPage + 544u64).toBytePtr())
    unsafe { sleepReq.write(KernelTimespec.fromNanos(2_000_000u64)) } // 2 ms
    let tStart = sysClockMonotonicNanos(tsScratch)
    let sleepRes = sysNanosleep(sleepReq, CPointer<KernelTimespec>())
    let tEnd = sysClockMonotonicNanos(tsScratch)
    let _ = vmemRelease(scratchPage, 4096u64)
    if (!assertCond(sleepRes.isOk() && tEnd > tStart && (tEnd - tStart) >= 1_000_000u64,
        "CLOCK_MONOTONIC + nanosleep(2ms) elapsed >= 1ms")) {
        return false
    }

    println("[PASS] rt_sys (mmap/mprotect/MADV_DONTNEED, memfd dual-map, 12B epoll_pwait, CLOCK_MONOTONIC)")
    return true
}

// 3. Test `rt_mem` `RawPtr<T>`, overlap-safe `rawMemMove`, atomics, `IntrusiveList`, `MmapBumpArena` & `MmapSlabAllocator`
@C
struct TestListElem {
    public var tag: UInt64 = 0u64       // +0
    public var payload: UInt64 = 0u64   // +8
    public var link: IntrusiveNode = IntrusiveNode() // +16 (non-zero offset tests containerOf!)
}

func testRtMemDataAndAtomics(): Bool {
    let page = vmemCommitAnon(4096u64)
    if (!assertCond(page != 0u64, "vmemCommitAnon for rt_mem tests")) {
        return false
    }

    // 3a. `RawAddr` & `RawPtr<UInt64>` + overlap-safe `rawMemMove`
    let unaligned = RawAddr.make(page + 13u64)
    if (!assertCond(unaligned.alignUp(16u64).raw == page + 16u64 &&
        unaligned.alignDown(16u64).raw == page &&
        RawAddr.make(page).isAligned(4096u64), "RawAddr alignment helpers")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }
    let rp = RawPtr<UInt64>.fromAddr(page)
    rp.writeAt(0, 0xAAAA_0001u64)
    rp.writeAt(1, 0xBBBB_0002u64)
    if (!assertCond(rp.add(1).read() == 0xBBBB_0002u64 && rp.byteOffset(8).read() == 0xBBBB_0002u64,
        "RawPtr<UInt64> readAt/writeAt/add/byteOffset")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }

    // Forward overlapping move (`dst = src + 3`, 16 bytes)
    let bufBase = page + 128u64
    var k: UInt64 = 0u64
    while (k < 16u64) {
        unsafe { RawAddr.make(bufBase + k).toBytePtr().write(UInt8(k + 1u64)) }
        k = k + 1u64
    }
    rawMemMove(bufBase + 3u64, bufBase, 16u64)
    var moveOk = true
    k = 0u64
    while (k < 16u64) {
        let got = unsafe { RawAddr.make(bufBase + 3u64 + k).toBytePtr().read() }
        if (got != UInt8(k + 1u64)) {
            moveOk = false
        }
        k = k + 1u64
    }
    if (!assertCond(moveOk, "rawMemMove overlapping forward range preserved all 16 bytes")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }

    // 3b. Hardware lock-free 32-bit & 64-bit atomics
    let u32Ptr = RawAddr.make(page + 256u64).toU32Ptr()
    let u64Ptr = RawAddr.make(page + 264u64).toU64Ptr()
    let exp64Ptr = RawAddr.make(page + 272u64).toU64Ptr()

    atomicStoreReleaseU32(u32Ptr, 10u32)
    let oldAdd32 = atomicFetchAddU32(u32Ptr, 5u32)
    let oldOr32 = atomicFetchOrU32(u32Ptr, 0x10u32)
    let oldAnd32 = atomicFetchAndU32(u32Ptr, 0x1Du32)
    let casHit32 = atomicCasBoolU32(u32Ptr, 0x1Du32, 0x42u32)
    let casMiss32 = atomicCasBoolU32(u32Ptr, 0x1Du32, 0x99u32)
    if (!assertCond(oldAdd32 == 10u32 && oldOr32 == 15u32 && oldAnd32 == 31u32 &&
        casHit32 && !casMiss32 && atomicLoadAcquireU32(u32Ptr) == 0x42u32,
        "32-bit hardware lock-free atomics")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }

    atomicStoreReleaseU64(u64Ptr, 100u64)
    unsafe { exp64Ptr.write(999u64) }
    let cmpxMiss = atomicCompareExchangeU64(u64Ptr, exp64Ptr, 200u64)
    let updatedExp = unsafe { exp64Ptr.read() }
    let cmpxHit = atomicCompareExchangeU64(u64Ptr, exp64Ptr, 200u64)
    let prevXchg = atomicExchangeU64(u64Ptr, 0xF00Du64)
    if (!assertCond(!cmpxMiss && updatedExp == 100u64 && cmpxHit && prevXchg == 200u64 &&
        atomicLoadAcquireU64(u64Ptr) == 0xF00Du64,
        "64-bit hardware lock-free atomics & compareExchange expected update")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }

    // 3c. `MmapSlabAllocator` + ZGC-style `IntrusiveList` (`nodeOffset == 16`)
    let slabPtr = CPointer<MmapSlabAllocator>(RawAddr.make(page + 512u64).toBytePtr())
    let listPtr = CPointer<IntrusiveList>(RawAddr.make(page + 640u64).toBytePtr())
    if (!assertCond(mmapSlabInit(slabPtr, UInt32(sizeOf<TestListElem>())), "mmapSlabInit")) {
        let _ = vmemRelease(page, 4096u64)
        return false
    }
    intrusiveListInit(listPtr, 16u64) // `link` is at +16 inside `TestListElem`

    let e1 = mmapSlabAlloc(slabPtr)
    let e2 = mmapSlabAlloc(slabPtr)
    let e3 = mmapSlabAlloc(slabPtr)
    let e4 = mmapSlabAlloc(slabPtr)
    var i: UInt64 = 0u64
    let addrs: VArray<UInt64, $4> = [e1, e2, e3, e4]
    while (i < 4u64) {
        let ep = RawPtr<TestListElem>.fromAddr(addrs[Int64(i)]).ptr
        var item = TestListElem()
        item.tag = (i + 1u64) * 10u64
        item.payload = (i + 1u64) * 100u64
        unsafe { ep.write(item) }
        intrusiveNodeInit(intrusiveNodeFromAddr(addrs[Int64(i)] + 16u64))
        i = i + 1u64
    }

    // Build order: [e2(20), e1(10), e3(30), e4(40)] -> then insertBefore(e3, ...) & remove(e1)
    let ok1 = intrusiveListInsertFirst(listPtr, e1)
    let ok2 = intrusiveListInsertFirst(listPtr, e2)
    let ok4 = intrusiveListInsertLast(listPtr, e4)
    let ok3 = intrusiveListInsertBefore(listPtr, e4, e3)
    // Fail-closed double-insert check: e3 is already linked, must return false!
    let dupReject = !intrusiveListInsertLast(listPtr, e3)
    let ringValid = intrusiveListVerify(listPtr) && intrusiveListSize(listPtr) == 4u64

    // Forward walk tags: 20, 10, 30, 40
    var fwdCode: UInt64 = 0u64
    var cur = intrusiveListFirst(listPtr)
    while (cur != 0u64) {
        let t = unsafe { RawPtr<TestListElem>.fromAddr(cur).ptr.read().tag }
        fwdCode = fwdCode * 100u64 + t
        cur = intrusiveListNext(listPtr, cur)
    }

    // Remove middle `e1` and pop ends
    let remMid = intrusiveListRemove(listPtr, e1)
    let unlinkedAfterRem = intrusiveNodeIsUnlinked(intrusiveNodeFromAddr(e1 + 16u64))
    let pFirst = intrusiveListPopFirst(listPtr)
    let pLast = intrusiveListPopLast(listPtr)
    let pOnly = intrusiveListPopFirst(listPtr)
    let emptyAfter = intrusiveListIsEmpty(listPtr) && intrusiveListVerify(listPtr)

    // Return all 4 slots to `MmapSlabAllocator` -> mapped page count must return to 0!
    mmapSlabFree(slabPtr, e1)
    mmapSlabFree(slabPtr, e2)
    mmapSlabFree(slabPtr, e3)
    mmapSlabFree(slabPtr, e4)
    let mappedAfterFree = mmapSlabMappedPages(slabPtr)
    mmapSlabDestroy(slabPtr)

    // 3d. `MmapBumpArena` alignment, capacity & `@OverflowWrapping` wraparound guards
    let arenaPtr = CPointer<MmapBumpArena>(RawAddr.make(page + 768u64).toBytePtr())
    let arenaOk = mmapBumpArenaInit(arenaPtr, 8192u64)
    let a1 = mmapBumpArenaAlloc(arenaPtr, 24u64, 16u64)
    let a2 = mmapBumpArenaAlloc(arenaPtr, 128u64, 64u64)
    let cursorBeforeWrap = rawReadU64(page + 768u64 + 16u64)
    let aOverflowCap = mmapBumpArenaAlloc(arenaPtr, 16384u64, 16u64)
    let aOverflowWrap1 = mmapBumpArenaAlloc(arenaPtr, 0xFFFF_FFFF_FFFF_FFF8u64, 16u64)
    let aOverflowWrap2 = mmapBumpArenaAlloc(arenaPtr, 0x8000_0000_0000_0000u64, 64u64)
    let aBadAlign = mmapBumpArenaAlloc(arenaPtr, 16u64, 24u64) // non-power-of-two align rejected
    let cursorAfterWrap = rawReadU64(page + 768u64 + 16u64)
    mmapBumpArenaDestroy(arenaPtr)
    let _ = vmemRelease(page, 4096u64)

    if (!assertCond(ok1 && ok2 && ok3 && ok4 && dupReject && ringValid &&
        fwdCode == 20103040u64 && remMid && unlinkedAfterRem &&
        pFirst == e2 && pLast == e4 && pOnly == e3 && emptyAfter && mappedAfterFree == 0u32,
        "IntrusiveList ZGC invariants + MmapSlabAllocator full-page reclamation")) {
        return false
    }
    if (!assertCond(arenaOk && (a1 & 15u64) == 0u64 && (a2 & 63u64) == 0u64 && a2 >= a1 + 24u64 &&
        aOverflowCap == 0u64 && aOverflowWrap1 == 0u64 && aOverflowWrap2 == 0u64 &&
        aBadAlign == 0u64 && cursorBeforeWrap == cursorAfterWrap,
        "MmapBumpArena lock-free aligned bump & wraparound overflow guards")) {
        return false
    }

    println("[PASS] rt_mem (RawPtr<T>, rawMemMove, lock-free atomics, IntrusiveList, MmapSlabAllocator, MmapBumpArena)")
    return true
}

// 4. Multi-threaded contention test for `SpinLock` (4B), `TicketLock` (8B), `FutexMutex` (4B)
//    + Stage-C `StoreBarrierBufferClean` `current@+512` ABI verification
@C
struct ContentionBenchState {
    public var spinLock: SpinLock = SpinLock()
    public var _pad0: UInt32 = 0u32
    public var spinCount: UInt64 = 0u64
    public var spinActive: UInt32 = 0u32
    public var spinViolation: UInt32 = 0u32

    public var ticketLock: TicketLock = TicketLock()
    public var ticketCount: UInt64 = 0u64
    public var ticketActive: UInt32 = 0u32
    public var ticketViolation: UInt32 = 0u32

    public var futexMutex: FutexMutex = FutexMutex()
    public var _pad1: UInt32 = 0u32
    public var futexCount: UInt64 = 0u64
    public var futexActive: UInt32 = 0u32
    public var futexViolation: UInt32 = 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func runLockContentionWorker(stateAddr: UInt64, iters: UInt64): Unit {
    let spinPtr = CPointer<SpinLock>(RawAddr.make(stateAddr + 0u64).toBytePtr())
    let spinCountPtr = RawAddr.make(stateAddr + 8u64).toU64Ptr()
    let spinActivePtr = RawAddr.make(stateAddr + 16u64).toU32Ptr()
    let spinViolPtr = RawAddr.make(stateAddr + 20u64).toU32Ptr()

    let ticketPtr = CPointer<TicketLock>(RawAddr.make(stateAddr + 24u64).toBytePtr())
    let ticketCountPtr = RawAddr.make(stateAddr + 32u64).toU64Ptr()
    let ticketActivePtr = RawAddr.make(stateAddr + 40u64).toU32Ptr()
    let ticketViolPtr = RawAddr.make(stateAddr + 44u64).toU32Ptr()

    let futexPtr = CPointer<FutexMutex>(RawAddr.make(stateAddr + 48u64).toBytePtr())
    let futexCountPtr = RawAddr.make(stateAddr + 56u64).toU64Ptr()
    let futexActivePtr = RawAddr.make(stateAddr + 64u64).toU32Ptr()
    let futexViolPtr = RawAddr.make(stateAddr + 68u64).toU32Ptr()

    var i: UInt64 = 0u64
    while (i < iters) {
        // 1) SpinLock critical section + mutual-exclusion detector
        spinLockAcquire(spinPtr)
        if (atomicFetchAddU32(spinActivePtr, 1u32) != 0u32) {
            let _ = atomicFetchAddU32(spinViolPtr, 1u32)
        }
        let sc = unsafe { spinCountPtr.read() }
        unsafe { spinCountPtr.write(sc + 1u64) }
        let _ = atomicFetchSubU32(spinActivePtr, 1u32)
        spinLockRelease(spinPtr)

        // 2) TicketLock critical section + mutual-exclusion detector
        ticketLockAcquire(ticketPtr)
        if (atomicFetchAddU32(ticketActivePtr, 1u32) != 0u32) {
            let _ = atomicFetchAddU32(ticketViolPtr, 1u32)
        }
        let tc = unsafe { ticketCountPtr.read() }
        unsafe { ticketCountPtr.write(tc + 1u64) }
        let _ = atomicFetchSubU32(ticketActivePtr, 1u32)
        ticketLockRelease(ticketPtr)

        // 3) FutexMutex critical section + mutual-exclusion detector (`SYS_futex` wait/wake)
        futexMutexLock(futexPtr)
        if (atomicFetchAddU32(futexActivePtr, 1u32) != 0u32) {
            let _ = atomicFetchAddU32(futexViolPtr, 1u32)
        }
        let fc = unsafe { futexCountPtr.read() }
        unsafe { futexCountPtr.write(fc + 1u64) }
        let _ = atomicFetchSubU32(futexActivePtr, 1u32)
        futexMutexUnlock(futexPtr)

        i = i + 1u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func runSlabContentionWorker(
    slabAddr: UInt64,
    scratchBase: UInt64,
    workerId: UInt64,
    rounds: UInt64,
    errCountAddr: UInt64
): Unit {
    let slabPtr = CPointer<MmapSlabAllocator>(RawAddr.make(slabAddr).toBytePtr())
    let errPtr = RawAddr.make(errCountAddr).toU32Ptr()
    // Each worker owns a 32-slot pointer array (`32 * 8 = 256 B`) inside `scratchBase`
    let mySlotsBase = scratchBase + workerId * 256u64
    var r: UInt64 = 0u64
    while (r < rounds) {
        var k: UInt64 = 0u64
        while (k < 32u64) {
            let slot = mmapSlabAlloc(slabPtr)
            rawWriteU64(mySlotsBase + k * 8u64, slot)
            if (slot == 0u64) {
                let _ = atomicFetchAddU32(errPtr, 1u32)
            } else {
                let stamp = (workerId << 48u64) ^ (r << 16u64) ^ (k + 0xA5A5u64)
                rawWriteU64(slot, stamp)
                rawWriteU64(slot + 504u64, stamp ^ 0xFFFF_0000_FFFF_0000u64)
            }
            k = k + 1u64
        }
        k = 0u64
        while (k < 32u64) {
            let slot = rawReadU64(mySlotsBase + k * 8u64)
            if (slot != 0u64) {
                let stamp = (workerId << 48u64) ^ (r << 16u64) ^ (k + 0xA5A5u64)
                if (rawReadU64(slot) != stamp ||
                    rawReadU64(slot + 504u64) != (stamp ^ 0xFFFF_0000_FFFF_0000u64)) {
                    let _ = atomicFetchAddU32(errPtr, 1u32)
                }
                mmapSlabFree(slabPtr, slot)
            }
            k = k + 1u64
        }
        r = r + 1u64
    }
}

func testRtMemLocksAndStoreBarrierABI(): Bool {
    // Verify lock sizes, 8-byte AArch64-safe `TicketLock` alignment & Stage-C `StoreBarrierBufferClean` ABI
    if (!assertCond(UInt64(sizeOf<SpinLock>()) == 4u64 &&
        UInt64(sizeOf<TicketLock>()) == 8u64 &&
        UInt64(alignOf<TicketLock>()) == 8u64 &&
        UInt64(sizeOf<FutexMutex>()) == 4u64,
        "SpinLock==4B, TicketLock==8B (align 8), FutexMutex==4B (zero 40B std::mutex bloat)")) {
        return false
    }

    let sbbPage = vmemCommitAnon(4096u64)
    let sbbPtr = CPointer<StoreBarrierBufferClean>(RawAddr.make(sbbPage).toBytePtr())
    var initSbb = StoreBarrierBufferClean()
    initSbb.current = 0xCAFE_0512u64
    unsafe { sbbPtr.write(initSbb) }
    let currentAt512 = unsafe { RawAddr.make(sbbPage + STORE_BARRIER_BUFFER_CLEAN_CURRENT_OFFSET).toU64Ptr().read() }
    let sbbTotalSize = UInt64(sizeOf<StoreBarrierBufferClean>())
    let _ = vmemRelease(sbbPage, 4096u64)
    if (!assertCond(UInt64(sizeOf<StoreBarrierEntryClean>()) == 16u64 &&
        currentAt512 == 0xCAFE_0512u64 &&
        sbbTotalSize == 808u64,
        "StoreBarrierBufferClean current@+512 exact offset & 808B total size")) {
        return false
    }

    // 4 parallel workers × 25,000 iterations = 100,000 contended acquisitions per lock
    let statePage = vmemCommitAnon(4096u64)
    let stPtr = CPointer<ContentionBenchState>(RawAddr.make(statePage).toBytePtr())
    unsafe { stPtr.write(ContentionBenchState()) }

    let itersPerWorker: UInt64 = 25000u64
    let f0 = spawn { runLockContentionWorker(statePage, itersPerWorker) }
    let f1 = spawn { runLockContentionWorker(statePage, itersPerWorker) }
    let f2 = spawn { runLockContentionWorker(statePage, itersPerWorker) }
    let f3 = spawn { runLockContentionWorker(statePage, itersPerWorker) }
    f0.get()
    f1.get()
    f2.get()
    f3.get()

    let finalState = unsafe { stPtr.read() }
    let _ = vmemRelease(statePage, 4096u64)

    let expectedTotal: UInt64 = 100000u64
    if (!assertCond(finalState.spinCount == expectedTotal && finalState.spinViolation == 0u32,
        "SpinLock 4x25k contended increments == 100,000 (0 mutual-exclusion violations)")) {
        return false
    }
    if (!assertCond(finalState.ticketCount == expectedTotal &&
        finalState.ticketViolation == 0u32 &&
        finalState.ticketLock.nextTicket() == UInt32(expectedTotal) &&
        finalState.ticketLock.nowServing() == UInt32(expectedTotal),
        "TicketLock 4x25k FIFO contended increments == 100,000 (0 violations)")) {
        return false
    }
    if (!assertCond(finalState.futexCount == expectedTotal && finalState.futexViolation == 0u32,
        "FutexMutex 4x25k SYS_futex contended increments == 100,000 (0 violations)")) {
        return false
    }

    // 4-worker × 150 batches × 32 slots (512B/slot -> 7 slots/page => ~19 pages mapped/unmapped per wave!)
    // = 19,200 contended MmapSlabAllocator alloc+free operations exercising `mappedPages` vs `FutexMutex`
    let slabBenchPage = vmemCommitAnon(4096u64)
    let slabPtr = CPointer<MmapSlabAllocator>(RawAddr.make(slabBenchPage).toBytePtr())
    if (!assertCond(mmapSlabInit(slabPtr, 512u32), "mmapSlabInit 512B contended stress")) {
        let _ = vmemRelease(slabBenchPage, 4096u64)
        return false
    }
    let errAddr = slabBenchPage + 128u64
    rawWriteU32(errAddr, 0u32)
    let slotsScratch = slabBenchPage + 256u64
    let sf0 = spawn { runSlabContentionWorker(slabBenchPage, slotsScratch, 0u64, 150u64, errAddr) }
    let sf1 = spawn { runSlabContentionWorker(slabBenchPage, slotsScratch, 1u64, 150u64, errAddr) }
    let sf2 = spawn { runSlabContentionWorker(slabBenchPage, slotsScratch, 2u64, 150u64, errAddr) }
    let sf3 = spawn { runSlabContentionWorker(slabBenchPage, slotsScratch, 3u64, 150u64, errAddr) }
    sf0.get()
    sf1.get()
    sf2.get()
    sf3.get()
    let slabErrors = rawReadU32(errAddr)
    let pagesRemaining = mmapSlabMappedPages(slabPtr)
    mmapSlabDestroy(slabPtr)
    let _ = vmemRelease(slabBenchPage, 4096u64)
    if (!assertCond(slabErrors == 0u32 && pagesRemaining == 0u32,
        "MmapSlabAllocator 4x150x32=19,200 contended multi-page alloc/free (0 errors, 0 leaked pages)")) {
        return false
    }

    println("[PASS] rt_mem Locks, Slab Contention & ABI (4x25k locks + 19,200 contended slab ops + current@+512)")
    return true
}

main(): Int64 {
    println("=== cjcj-runtime L0/L1 Bare-Metal Substrate Verification Suite ===")
    if (!testRtAsmSubstrate()) {
        return 1
    }
    if (!testRtSysSubstrate()) {
        return 2
    }
    if (!testRtMemDataAndAtomics()) {
        return 3
    }
    if (!testRtMemLocksAndStoreBarrierABI()) {
        return 4
    }
    println("=== ALL L0/L1 SUBSTRATE TESTS PASSED (4/4 groups, 0 failures) ===")
    return 0
}
