package rt_api

import rt_sched.{testTakePendingSignal, g_sigPending, testSchedule, checkCallback, reapCallback, exchangePermits, schedMonotonicNanos, schedSetVdsoClock,
    checkSearchRollback, checkMonitorRescue, checkScheduleStorage, checkFailedSchedule}
import rt_loader.elfVdsoClockGettime
import rt_sys.{KernelTimespec, sysClockMonotonicNanos}
import rt_eh.{ehEndCatch, ehReArmStackGuard, ehBindFrameTable, ehWalkPrint, ehDemangle}
import rt_asm.{
    asmReadSp, asmSetSafepointHandler,
    CjContextX64, CjContextA64, CjContextWin64, CjSafepointFrameX64, CjSafepointFrameA64, CjSafepointFrame
}
import rt_mem.{
    rawReadU8, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64,
    atomicLoadAcquireU32, atomicStoreReleaseU32, atomicFetchAddU32, atomicTryDecrementU32, cpuPause,
    MmapSlabAllocator, mmapSlabInit, mmapSlabAlloc, mmapSlabFree, mmapSlabDestroy, mmapSlabMappedPages
}
import rt_obj.{
    scanEhTable, TypeInfoRaw, TTYPE_ENC_ABS_PTR, TTYPE_ENC_OMIT, CALLSITE_ENC_ULEB128,
    TYPE_KIND_CLASS, TI64_TYPE_OFFSET, TI64_SUPER_OFFSET, calculateArrayByteSize,
    BitsCursor, StackMapTableView, StackSlotStream, STACKMAP_FORMAT_PURE
}
import rt_sched.{MN_DISPATCH, MN_RETURN, g_schedManagerAbi, schedLiveScheduleRecursiveLockCreate}
import rt_zgc.{zGlobalsClearHeapRanges, zGlobalsPublishHeapRange, g_cjStoreGoodMask, g_cjLoadBadMask}
import rt_zgc_cycle.{zRuntimeHeapInit, zMccReadRefField, zSt, zMccInvokeGC, zMccNewObject,
    zRuntimeRegisterRootRange, zRuntimeUnregisterRootRange}
import rt_sys.{vmemCommitAnon, vmemGuardPages, vmemRelease}
import rt_zgc.{zMarkStripeSetCreate, zMarkTlsCreate, zMarkTlsPop, zMarkTlsPush, zMarkTlsFlush,
    zMarkTlsIsEmpty, ZMarkStackEntry, Z_MARK_STACK_FIRST_CAPACITY}

@FastNative
foreign func __real_calloc(count: UIntNative, size: UIntNative): CPointer<UInt8>
@FastNative
foreign func __real_free(ptr: CPointer<UInt8>): Unit

var failAllocation = 0i32
var failSize = 0u64
var trackSchedule = false
var descriptor = 0u64
var metadata = 0u64
var frees = 0u32

@C
func __wrap_calloc(count: UIntNative, size: UIntNative): CPointer<UInt8> {
    if (failAllocation > 0i32) {
        failAllocation--
        if (failAllocation == 0i32) { return CPointer<UInt8>() }
    }
    if (failSize != 0u64 && UInt64(size) == failSize) { return CPointer<UInt8>() }
    let ptr = unsafe { __real_calloc(count, size) }
    if (trackSchedule) {
        if (descriptor == 0u64) { descriptor = UInt64(ptr.toUIntNative()) }
        if (UInt64(size) >= 4736u64) { metadata = UInt64(ptr.toUIntNative()) }
    }
    return ptr
}

@C
func __wrap_free(ptr: CPointer<UInt8>): Unit {
    let addr = UInt64(ptr.toUIntNative())
    if (addr == descriptor) { frees += 1u32 }
    if (addr == metadata) { frees += 2u32 }
    unsafe { __real_free(ptr) }
}

@C
func handleRecycle(): Int32 {
    let sch = testSchedule()
    g_runtimeUsers = 1u32
    g_ctrlSlabAddr = vmemCommitAnon(RT_CTRL_SLAB_BYTES)
    unsafe { rtApiCounterPtr(CNT_INITIALIZED).write(1u64) }
    let slab = apiLiveSlab()
    var i = 0u64
    while (i <= TASK_POOL_DEFAULT_CAP) {
        failAllocation = 1i32
        if (rtApiRunTaskPure(1u64, 0u64, sch, true) != 0u64 || failAllocation != 0i32) { return 1i32 }
        i++
    }
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 0u64) { return 2i32 }
    let slot = rtApiRunTaskPure(1u64, 0u64, sch, true)
    if (slot == 0u64 || g_runtimeUsers != 2u32) { return 3i32 }
    let _ = rtApiLiveReleaseHandle(slot)
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 1u64) { return 4i32 }
    let _ = rtApiTaskSlotComplete(slot, 0u64)
    return Int32(rawReadU64(slab + LOFF_TASK_ACTIVE))
}

func checkPublication(rollover: Bool): Bool {
    let stripes = zMarkStripeSetCreate(2u64)
    let tls = zMarkTlsCreate(2u64)
    let count = if (rollover) { Z_MARK_STACK_FIRST_CAPACITY } else { 1u64 }
    var i = 0u64
    while (i < count) {
        let e = ZMarkStackEntry.forObject(8u64 * (i + 1u64), true, true, true, false)
        if (!zMarkTlsPush(tls, stripes, 0u64, e, false)) { return false }
        i++
    }
    failAllocation = 1i32
    let ok = if (rollover) {
        zMarkTlsPush(tls, stripes, 0u64, ZMarkStackEntry(), false)
    } else { zMarkTlsFlush(tls, stripes) }
    if (ok || failAllocation != 0i32 || zMarkTlsIsEmpty(tls)) { return false }
    if (!zMarkTlsFlush(tls, stripes) || !zMarkTlsIsEmpty(tls)) { return false }
    while (i > 0u64) {
        let (found, entry) = zMarkTlsPop(tls, stripes, 0u64)
        if (!found || entry.objectAddress() != 8u64 * i) { return false }
        i--
    }
    return zMarkTlsIsEmpty(tls)
}

@C
func stripeFlush(): Int32 {
    if (!checkPublication(false)) { return 1i32 }
    // Publish stripe zero, fail the second list node, and retry exactly once.
    let stripes = zMarkStripeSetCreate(2u64)
    let tls = zMarkTlsCreate(2u64)
    let e = ZMarkStackEntry.forObject(8u64, true, true, true, false)
    if (!zMarkTlsPush(tls, stripes, 0u64, e, false) ||
        !zMarkTlsPush(tls, stripes, 1u64, e, false)) { return 2i32 }
    failAllocation = 2i32
    if (zMarkTlsFlush(tls, stripes) || zMarkTlsIsEmpty(tls)) { return 3i32 }
    if (!zMarkTlsFlush(tls, stripes) || !zMarkTlsIsEmpty(tls)) { return 4i32 }
    if (!zMarkTlsPop(tls, stripes, 0u64)[0] || !zMarkTlsPop(tls, stripes, 1u64)[0]) { return 5i32 }
    if (zMarkTlsPop(tls, stripes, 0u64)[0] || zMarkTlsPop(tls, stripes, 1u64)[0]) { return 6i32 }
    return 0i32
}

@C
func stripeRollover(): Int32 { return if (checkPublication(true)) { 0i32 } else { 1i32 } }

@C
func callbackReap(): Int32 {
    let sch = testSchedule()
    let (pd, info) = checkCallback(sch)
    if (pd == 0u64 || info == 0u64) { return 1i32 }
    descriptor = pd
    metadata = info
    frees = 0u32
    reapCallback(sch)
    return if (frees == 3u32) { 0i32 } else { 2i32 }
}

@C
func lostWakeup(): Int32 {
    let sch = testSchedule()
    // Publish both before and after the last carrier becomes idle.
    if (!checkSearchRollback(sch, false, false)) { return 1i32 }
    if (!checkSearchRollback(sch, false, true)) { return 2i32 }
    if (!checkSearchRollback(sch, true, false)) { return 3i32 }
    if (!checkSearchRollback(sch, true, true)) { return 4i32 }
    if (!checkMonitorRescue(sch)) { return 5i32 }
    return 0i32
}

@C
func exchangeWorker(pair: UInt64): UInt64 {
    exchangePermits(pair + 4u64, pair)
    return 0u64
}

@C
func carrierPermits(): Int32 {
    // Start with two permits before either side waits. Repeatedly race
    // the second post against consumption and re-parking on the first.
    var permits = 2u64
    let pair = UInt64(unsafe { CPointer<UInt64>(inout permits).toUIntNative() })
    var id = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, exchangeWorker, pair) } != 0i32) { return 1 }
    exchangePermits(pair, pair + 4u64)
    if (unsafe { pthread_join(id, 0u64) } != 0i32 || rawReadU64(pair) != 2u64) { return 2 }
    return 0
}

@C
func failedClock(_: Int32, _: CPointer<KernelTimespec>): Int32 { return -1i32 }

@C
func schedulerClock(): Int32 {
    var scratch = VArray<UInt64, $512>(repeat: 0u64)
    var ts = KernelTimespec()
    let ptr = unsafe { CPointer<KernelTimespec>(inout ts) }
    let fail: CFunc<(Int32, CPointer<KernelTimespec>) -> Int32> = failedClock
    failAllocation = 1i32
    let vdso = elfVdsoClockGettime(UInt64(unsafe { CPointer<UInt64>(inout scratch).toUIntNative() }))
    var i = 0u32
    while (i < 10002u32) {
        if (i == 1u32) { let _ = schedSetVdsoClock(UInt64(CPointer<Unit>(fail).toUIntNative())) }
        if (i == 2u32) { let _ = schedSetVdsoClock(vdso) }
        let before = sysClockMonotonicNanos(ptr)
        let now = UInt64(schedMonotonicNanos())
        if (now == 0u64 || now < before || now > sysClockMonotonicNanos(ptr)) { return 1 }
        i++
    }
    if (failAllocation != 1i32) { return 2 }
    return 0
}


@C
func schedulerStorage(): Int32 {
    // Initialize the manager outside the fault-injection window.
    if (!checkScheduleStorage(1u32)) { return 1i32 }
    trackSchedule = true
    var n = 1u32
    while (n <= 129u32) {
        if (n == 1u32 || n == 31u32 || n == 32u32 || n == 33u32 || n == 64u32 ||
            n == 65u32 || n == 127u32 || n == 128u32 || n == 129u32) {
            descriptor = 0u64
            metadata = 0u64
            frees = 0u32
            if (!checkScheduleStorage(n) || frees != 3u32) { return Int32(n + 1u32) }
        }
        n++
    }
    var i = 1i32
    while (i <= 4i32) {
        descriptor = 0u64
        metadata = 0u64
        frees = 0u32
        failAllocation = i
        if (!checkFailedSchedule() || failAllocation != 0i32 ||
            frees != (if (i == 1i32) { 0u32 } else { 1u32 })) { return 150i32 + i }
        i++
    }
    return 0i32
}

// Split a scratch buffer into two registered slots with a plain slot
// between them. Aggregate min/max bounds would decode the gap incorrectly.
@C
func readRefRanges(): Int32 {
    var slots = VArray<UInt64, $3>(repeat: 0u64)
    let first = UInt64(unsafe { CPointer<UInt64>(inout slots).toUIntNative() })
    let gap = first + 8u64
    let second = first + 16u64
    if (zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64) == 0u64) { return 1 }
    zGlobalsClearHeapRanges()
    zGlobalsPublishHeapRange(first, gap)
    let good = (second << 16u64) | g_cjStoreGoodMask
    zSt(first, good)
    if (zMccReadRefField(0u64, first) != second) { return 2 }
    zGlobalsPublishHeapRange(second, second + 8u64)
    zSt(second, good)
    zSt(gap, first)
    if (zMccReadRefField(0u64, first) != second || zMccReadRefField(0u64, second) != second) { return 3 }
    if (zMccReadRefField(0u64, gap) != first || zMccReadRefField(1u64, gap) != first) { return 4 }
    zSt(gap, good)
    if (zMccReadRefField(0u64, gap) != good || zMccReadRefField(1u64, gap) != second) { return 5 }
    zSt(first, 0u64)
    if (zMccReadRefField(0u64, first) != 0u64) { return 6 }
    zSt(first, g_cjLoadBadMask)
    if (zMccReadRefField(0u64, first) != 0u64) { return 7 }
    zSt(first, (second << 16u64) | g_cjLoadBadMask)
    if (zMccReadRefField(0u64, first) != second || (rawReadU64(first) & g_cjLoadBadMask) != 0u64) { return 8 }
    return 0
}

// LSDA action chains must preserve cleanup
// (typeIdx == 0) after non-matching catches, decode 0x1B/0x1C PC-relative ttype
// encodings, and fail closed (never catch-all) on unrecognized ttype encodings.
@C
func lsdaCleanupAndEncoding(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let subTiAddr = page + 1024u64
    let otherTiAddr = page + 1280u64
    rawWriteU8(subTiAddr + UInt64(TI64_TYPE_OFFSET), UInt8(Int64(TYPE_KIND_CLASS) & 0xFF))
    rawWriteU64(subTiAddr + UInt64(TI64_SUPER_OFFSET), 0u64)
    rawWriteU8(otherTiAddr + UInt64(TI64_TYPE_OFFSET), UInt8(Int64(TYPE_KIND_CLASS) & 0xFF))
    rawWriteU64(otherTiAddr + UInt64(TI64_SUPER_OFFSET), 0u64)
    let subTi = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(subTiAddr)) }
    let otherTi = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(otherTiAddr)) }
    let fnStart: UIntNative = 0x10000

    // Case 1: ABS_PTR with catch(typeIdx=1 -> subTi) chained to cleanup(typeIdx=0).
    let lsda1 = page
    rawWriteU8(lsda1 + 0u64, TTYPE_ENC_OMIT)
    rawWriteU8(lsda1 + 1u64, TTYPE_ENC_ABS_PTR)
    // classInfoOff = 2 (csEnc+csLen) + 4 (cs entry) + 4 (action table) + 8 (1 abs ptr) = 18
    rawWriteU8(lsda1 + 2u64, 18u8)
    rawWriteU8(lsda1 + 3u64, CALLSITE_ENC_ULEB128)
    rawWriteU8(lsda1 + 4u64, 4u8)
    rawWriteU8(lsda1 + 5u64, 0x10u8)
    rawWriteU8(lsda1 + 6u64, 0x20u8)
    rawWriteU8(lsda1 + 7u64, 0x40u8)
    rawWriteU8(lsda1 + 8u64, 1u8) // actionEntry = 1
    // Action table at +9..+12: [typeIdx=1, next=+1], [typeIdx=0, next=0]
    rawWriteU8(lsda1 + 9u64, 1u8)
    rawWriteU8(lsda1 + 10u64, 1u8)
    rawWriteU8(lsda1 + 11u64, 0u8)
    rawWriteU8(lsda1 + 12u64, 0u8)
    // TType slot 1 at +13..+20 (exceptionTypeStart = +21 = 3 + 18)
    rawWriteU64(lsda1 + 13u64, subTiAddr)

    let p1 = unsafe { CPointer<UInt8>() + Int64(lsda1) }
    let r1Catch = unsafe { scanEhTable(p1, fnStart, fnStart + 0x18, subTi) }
    if (!r1Catch.hasLandingPad || !r1Catch.isCaught || r1Catch.typeIndex != 1u64) { return 2i32 }
    let r1Cleanup = unsafe { scanEhTable(p1, fnStart, fnStart + 0x18, otherTi) }
    if (!r1Cleanup.hasLandingPad || r1Cleanup.isCaught || r1Cleanup.typeIndex != 0u64 ||
        r1Cleanup.landingPad != fnStart + 0x40) { return 3i32 }

    // Case 2: 0x1B (DW_EH_PE_pcrel | DW_EH_PE_sdata4) with catch(typeIdx=1 -> subTi), no cleanup.
    let lsda2 = page + 128u64
    rawWriteU8(lsda2 + 0u64, TTYPE_ENC_OMIT)
    rawWriteU8(lsda2 + 1u64, 0x1Bu8)
    // classInfoOff = 2 + 4 + 2 (1 action entry) + 4 (sdata4) = 12
    rawWriteU8(lsda2 + 2u64, 12u8)
    rawWriteU8(lsda2 + 3u64, CALLSITE_ENC_ULEB128)
    rawWriteU8(lsda2 + 4u64, 4u8)
    rawWriteU8(lsda2 + 5u64, 0x10u8)
    rawWriteU8(lsda2 + 6u64, 0x20u8)
    rawWriteU8(lsda2 + 7u64, 0x40u8)
    rawWriteU8(lsda2 + 8u64, 1u8)
    rawWriteU8(lsda2 + 9u64, 1u8)
    rawWriteU8(lsda2 + 10u64, 0u8)
    let slot2 = lsda2 + 11u64
    rawWriteU32(slot2, UInt32(Int32(Int64(subTiAddr) - Int64(slot2))))

    let p2 = unsafe { CPointer<UInt8>() + Int64(lsda2) }
    let r2Miss = unsafe { scanEhTable(p2, fnStart, fnStart + 0x18, otherTi) }
    if (r2Miss.hasLandingPad) { return 4i32 }
    let r2Hit = unsafe { scanEhTable(p2, fnStart, fnStart + 0x18, subTi) }
    if (!r2Hit.hasLandingPad || !r2Hit.isCaught || r2Hit.typeIndex != 1u64) { return 5i32 }

    // Case 3: 0x1C (DW_EH_PE_pcrel | DW_EH_PE_sdata8).
    let lsda3 = page + 256u64
    rawWriteU8(lsda3 + 0u64, TTYPE_ENC_OMIT)
    rawWriteU8(lsda3 + 1u64, 0x1Cu8)
    // classInfoOff = 2 + 4 + 2 + 8 = 16
    rawWriteU8(lsda3 + 2u64, 16u8)
    rawWriteU8(lsda3 + 3u64, CALLSITE_ENC_ULEB128)
    rawWriteU8(lsda3 + 4u64, 4u8)
    rawWriteU8(lsda3 + 5u64, 0x10u8)
    rawWriteU8(lsda3 + 6u64, 0x20u8)
    rawWriteU8(lsda3 + 7u64, 0x40u8)
    rawWriteU8(lsda3 + 8u64, 1u8)
    rawWriteU8(lsda3 + 9u64, 1u8)
    rawWriteU8(lsda3 + 10u64, 0u8)
    let slot3 = lsda3 + 11u64
    rawWriteU64(slot3, UInt64(Int64(subTiAddr) - Int64(slot3)))

    let p3 = unsafe { CPointer<UInt8>() + Int64(lsda3) }
    let r3Miss = unsafe { scanEhTable(p3, fnStart, fnStart + 0x18, otherTi) }
    if (r3Miss.hasLandingPad) { return 6i32 }
    let r3Hit = unsafe { scanEhTable(p3, fnStart, fnStart + 0x18, subTi) }
    if (!r3Hit.hasLandingPad || !r3Hit.isCaught || r3Hit.typeIndex != 1u64) { return 7i32 }

    // Case 4: Unrecognized ttypeEncoding (0x55) must fail closed, never catch-all.
    let lsda4 = page + 384u64
    rawWriteU8(lsda4 + 0u64, TTYPE_ENC_OMIT)
    rawWriteU8(lsda4 + 1u64, 0x55u8)
    rawWriteU8(lsda4 + 2u64, 16u8)
    rawWriteU8(lsda4 + 3u64, CALLSITE_ENC_ULEB128)
    rawWriteU8(lsda4 + 4u64, 4u8)
    rawWriteU8(lsda4 + 5u64, 0x10u8)
    rawWriteU8(lsda4 + 6u64, 0x20u8)
    rawWriteU8(lsda4 + 7u64, 0x40u8)
    rawWriteU8(lsda4 + 8u64, 1u8)
    rawWriteU8(lsda4 + 9u64, 1u8)
    rawWriteU8(lsda4 + 10u64, 0u8)
    rawWriteU64(lsda4 + 11u64, subTiAddr)

    let p4 = unsafe { CPointer<UInt8>() + Int64(lsda4) }
    let r4 = unsafe { scanEhTable(p4, fnStart, fnStart + 0x18, otherTi) }
    if (r4.hasLandingPad) { return 8i32 }

    return 0i32
}

// MN_DISPATCH must not overwrite a saved
// CARRIER_STACK_GUARD with 0 when a task parks with its guard temporarily disarmed.
@C
func stackGuardPreemptPreserve(): Int32 {
    let workerTls = vmemCommitAnon(CARRIER_BYTES)
    let taskTls = vmemCommitAnon(CARRIER_BYTES)
    let mutatorBuf = vmemCommitAnon(4096u64)
    if (workerTls == 0u64 || taskTls == 0u64 || mutatorBuf == 0u64) { return 1i32 }
    rawWriteU64(workerTls + 8u64, mutatorBuf)
    if (!rtSetCarrier(workerTls)) { return 2i32 }
    let guardAddr = 0x7000_1234_0000u64
    rawWriteU64(taskTls + 40u64, guardAddr)
    let _ = unsafe { rtWorkerHook(MN_DISPATCH, taskTls, 0u64) }
    if (rawReadU64(taskTls + CARRIER_STACK_GUARD) != guardAddr) { return 3i32 }
    // Simulate guard disarm during StackOverflowError construction followed by preemption/re-dispatch.
    rawWriteU64(taskTls + 40u64, 0u64)
    let _ = unsafe { rtWorkerHook(MN_RETURN, 0u64, 0u64) }
    let _ = unsafe { rtWorkerHook(MN_DISPATCH, taskTls, 0u64) }
    if (rawReadU64(taskTls + CARRIER_STACK_GUARD) != guardAddr) { return 4i32 }
    let _ = unsafe { rtWorkerHook(MN_RETURN, 0u64, 0u64) }
    let _ = rtSetCarrier(0u64)
    return 0i32
}

// ehEndCatch and rtSafepoint must re-arm
// TLD+40 from CARRIER_STACK_GUARD once SP has unwound safely above savedGuard.
@C
func stackGuardDeepRearm(): Int32 {
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64) { return 1i32 }
    if (!rtSetCarrier(tls)) { return 2i32 }
    let sp = asmReadSp()
    let lowGuard = sp - 65536u64
    // Case 1: ehEndCatch re-arms when SP > savedGuard.
    rawWriteU64(tls + CARRIER_STACK_GUARD, lowGuard)
    rawWriteU64(tls + 40u64, 0u64)
    ehEndCatch()
    if (rawReadU64(tls + 40u64) != lowGuard) { return 3i32 }

    // Case 2: rtSafepoint re-arms when SP > savedGuard.
    rawWriteU64(tls + 40u64, 0u64)
    let _ = unsafe { rtSafepoint(tls) }
    if (rawReadU64(tls + 40u64) != lowGuard) { return 4i32 }

    // Case 3: do NOT re-arm while SP <= savedGuard (still inside overflow margin).
    let highGuard = sp + 65536u64
    rawWriteU64(tls + CARRIER_STACK_GUARD, highGuard)
    rawWriteU64(tls + 40u64, 0u64)
    ehEndCatch()
    let _ = unsafe { rtSafepoint(tls) }
    if (rawReadU64(tls + 40u64) != 0u64) { return 5i32 }

    let _ = rtSetCarrier(0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyRegisterFromChildFrame(ti: UInt64, outNode: UInt64, outBlock: UInt64, outBytes: UInt64): UInt64 {
    var roots = VArray<UInt64, $5>(repeat: 0u64)
    let frame = UInt64(unsafe { CPointer<UInt64>(inout roots).toUIntNative() })
    let (node, buf) = rtAllocRootRangeBuf(frame, 1024u64)
    if (node == 0u64 || buf == 0u64) { return 0u64 }
    let block = rawReadU64(frame)
    let bytes = rawReadU64(block + 8u64)
    zRuntimeRegisterRootRange(node, buf, buf + 1024u64)
    let obj = zMccNewObject(ti, 32u32)
    if (obj == 0u64) { return 0u64 }
    rawWriteU64(obj + 8u64, 0xCAFE_BABE_1234_5678u64)
    rawWriteU64(buf + 600u64, obj)
    rawWriteU64(outNode, node)
    rawWriteU64(outBlock, block)
    rawWriteU64(outBytes, bytes)
    return obj ^ 0x5A5A_5A5A_5A5A_5A5Au64
}

// rtAllocRootRangeBuf embeds the ZRS_ROOT_RANGES
// node off-heap inside the vmem block so returning/unwinding past rtApply's stack
// frame never leaves a dangling stack node in ZRS_ROOT_RANGES.
@C
@OverflowWrapping
func rtApplyOffHeapRootNode(): Int32 {
    if (zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64) == 0u64) { return 1i32 }
    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    rawWriteU8(ti + UInt64(TI64_TYPE_OFFSET), UInt8(Int64(TYPE_KIND_CLASS) & 0xFF))
    rawWriteU32(ti + 28u64, 24u32) // TI64_INSTANCE_SIZE_OFFSET
    var node = 0u64
    var block = 0u64
    var bytes = 0u64
    let masked = rtApplyRegisterFromChildFrame(
        ti,
        UInt64(unsafe { CPointer<UInt64>(inout node).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt64>(inout block).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt64>(inout bytes).toUIntNative() })
    )
    if (masked == 0u64 || node == 0u64 || block == 0u64) { return 3i32 }
    // Verify the registered node is off-heap inside the vmem block (not on the unwound stack).
    if (node != block + 32u64) { return 4i32 }
    // Overwrite stack area where child frame lived, then run 2 full ZGC cycles.
    var scrub = VArray<UInt64, $64>(repeat: 0xDEAD_BEEF_DEAD_BEEFu64)
    if (scrub[0] == 0u64) { return 5i32 }
    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)
    let expected = masked ^ 0x5A5A_5A5A_5A5A_5A5Au64
    if (rawReadU64(block + 64u64 + 600u64) != expected) { return 6i32 }
    if (rawReadU64(expected + 8u64) != 0xCAFE_BABE_1234_5678u64) { return 7i32 }
    zRuntimeUnregisterRootRange(node)
    let _ = vmemRelease(block, bytes)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

// EH/Signal guard invariants: ehReArmStackGuard stays disarmed during
// StackOverflowError construction when EH_SLOT_OFF_INIT_RETURN != 0, and
// ehWalk rejects non-monotone / cyclic frame pointer chains and terminates.
@C
func ehWalkMonotoneAndGuardConstruct(): Int32 {
    let tls = vmemCommitAnon(CARRIER_BYTES)
    let wrapper = vmemCommitAnon(1024u64)
    if (tls == 0u64 || wrapper == 0u64) { return 1i32 }
    if (!rtSetCarrier(tls)) { return 2i32 }

    let sp = asmReadSp()
    let lowGuard = sp - 65536u64
    rawWriteU64(tls + CARRIER_STACK_GUARD, lowGuard)
    rawWriteU64(tls + 40u64, 0u64)
    rawWriteU64(tls + 80u64, wrapper) // TLD_OFFSET_EH_WRAPPER

    // Guard stays disarmed when EH_SLOT_OFF_INIT_RETURN (+80) is non-zero.
    rawWriteU64(wrapper + 80u64, 0xDEAD_BEEFu64)
    ehReArmStackGuard(tls)
    let _ = unsafe { rtSafepoint(tls) }
    if (rawReadU64(tls + 40u64) != 0u64) { return 3i32 }

    // Once construction finishes (INIT_RETURN == 0), ehReArmStackGuard re-arms normally.
    rawWriteU64(wrapper + 80u64, 0u64)
    ehReArmStackGuard(tls)
    if (rawReadU64(tls + 40u64) != lowGuard) { return 4i32 }

    // Corrupt cyclic frame chain (frame0.caller == frame0) must terminate ehWalk.
    let scratch = vmemCommitAnon(4096u64)
    if (scratch == 0u64) { return 5i32 }
    let tbl = scratch
    let stackInfo = scratch + 512u64
    let topCtx = scratch + 1280u64
    let cyclicFrame = scratch + 2048u64
    // FrameAddress: +0 = caller FA (self-loop!), +8 = return PC (non-zero)
    rawWriteU64(cyclicFrame + 0u64, cyclicFrame)
    rawWriteU64(cyclicFrame + 8u64, 0x1000u64)
    // Top UnwindContext (info@+8, frame@+16: fa@+32, ip@+40; status@+88)
    rawWriteU64(topCtx + 32u64, cyclicFrame)
    rawWriteU64(topCtx + 40u64, 0x2000u64)
    rawWriteU32(topCtx + 88u64, 1u32)
    // StackInfo: stream@+8, SS_TOP_CONTEXT@stream+24
    rawWriteU64(stackInfo + 8u64 + 24u64, topCtx)
    // Mock EhFrameTable: FT_INTERP_START_PTR@136 and FT_INTERP_END_PTR@144 point to zero word.
    let zeroWord = scratch + 3072u64
    rawWriteU64(tbl + 136u64, zeroWord)
    rawWriteU64(tbl + 144u64, zeroWord)
    let _ = ehBindFrameTable(tbl)
    let _ = ehWalkPrint(stackInfo)
    let _ = ehBindFrameTable(0u64)

    let _ = rtSetCarrier(0u64)
    let _ = vmemRelease(scratch, 4096u64)
    let _ = vmemRelease(wrapper, 1024u64)
    let _ = vmemRelease(tls, CARRIER_BYTES)
    return 0i32
}

// mmapSlabDestroy must release BOTH fullPages and nonFullPages.
@C
func slabDestroyFullPages(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let slab1 = unsafe { CPointer<MmapSlabAllocator>(CPointer<UInt8>() + Int64(page)) }
    // slotSize = 2500 -> 1 slot per 4 KiB page -> every alloc produces an immediately full page.
    if (!mmapSlabInit(slab1, 2500u32)) { return 2i32 }
    let a = mmapSlabAlloc(slab1)
    let b = mmapSlabAlloc(slab1)
    let c = mmapSlabAlloc(slab1)
    if (a == 0u64 || b == 0u64 || c == 0u64) { return 3i32 }
    if (mmapSlabMappedPages(slab1) != 3u32) { return 4i32 }
    // Freeing one full single-slot page must move it back and release it (mappedPages -> 2).
    mmapSlabFree(slab1, b)
    if (mmapSlabMappedPages(slab1) != 2u32) { return 5i32 }
    // Destroying with 2 live full pages must unmap both full pages without leaking.
    mmapSlabDestroy(slab1)
    if (mmapSlabMappedPages(slab1) != 0u32) { return 6i32 }

    // Also test mixed full + non-full pages (slotSize = 1024 -> 3 slots per page).
    let slab2 = unsafe { CPointer<MmapSlabAllocator>(CPointer<UInt8>() + Int64(page + 256u64)) }
    if (!mmapSlabInit(slab2, 1024u32)) { return 7i32 }
    let s1 = mmapSlabAlloc(slab2)
    let s2 = mmapSlabAlloc(slab2)
    let s3 = mmapSlabAlloc(slab2) // page 1 now full
    let s4 = mmapSlabAlloc(slab2) // page 2 non-full
    if (s1 == 0u64 || s2 == 0u64 || s3 == 0u64 || s4 == 0u64) { return 8i32 }
    if (mmapSlabMappedPages(slab2) != 2u32) { return 9i32 }
    mmapSlabDestroy(slab2)
    if (mmapSlabMappedPages(slab2) != 0u32) { return 10i32 }

    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

// rtApiSpawnTask overflowing the 256-slot local deque
// spills the displaced runnext task instead of dropping it.
@C
func spawnTaskOverflowNoDrop(): Int32 {
    if (!rtApiInit()) { return 1i32 }
    let total: UInt64 = 300u64
    var i: UInt64 = 1u64
    while (i <= total) {
        if (!rtApiSpawnTask(i, false)) { return 2i32 }
        i += 1u64
    }
    if (rtApiGetActiveTaskCount() != total) { return 3i32 }

    var seen = VArray<UInt8, $301>(repeat: 0u8)
    var drained: UInt64 = 0u64
    while (true) {
        let tok = if ((drained & 1u64) == 0u64) {
            let s = rtApiStealTask()
            if (s != 0u64) { s } else { rtApiPopLocalTask() }
        } else {
            let p = rtApiPopLocalTask()
            if (p != 0u64) { p } else { rtApiStealTask() }
        }
        if (tok == 0u64) { break }
        if (tok < 1u64 || tok > total) { return 4i32 }
        if (seen[Int64(tok)] != 0u8) { return 5i32 } // duplicate!
        seen[Int64(tok)] = 1u8
        drained += 1u64
    }
    if (drained != total) { return 6i32 }
    if (rtApiGetActiveTaskCount() != 0u64) { return 7i32 }
    i = 1u64
    while (i <= total) {
        if (seen[Int64(i)] != 1u8) { return 8i32 } // dropped!
        i += 1u64
    }
    if (!rtApiShutdown()) { return 9i32 }
    return 0i32
}

// Regression test for stackmap bounds and bit-cursor reads:
// 1. BitsCursor.getBits loads only needed bytes (1-byte record flush against PROT_NONE).
// 2. StackMapTableView.decode computes rowBits * recordNum in UInt64 and caps rowBits.
// 3. getDerivedPtrRows rejects totalDerivedRows == 0xFFFFFFFF without wrap.
// 4. StackSlotStream bounds WAH run-length expansion by budget.
@C
func stackMapBoundsAndOverflow(): Int32 {
    let mem = vmemCommitAnon(8192u64)
    if (mem == 0u64) { return 1i32 }
    if (!vmemGuardPages(mem + 4096u64, 4096u64)) {
        let _ = vmemRelease(mem, 8192u64)
        return 2i32
    }

    // 1. 1-byte record 0x04 at mem+4095 flush against PROT_NONE guard page.
    let lastByte = mem + 4095u64
    rawWriteU8(lastByte, 0x04u8)
    let cur1 = BitsCursor(unsafe { CPointer<UInt8>() + Int64(lastByte) }, 0u32)
    if (unsafe { cur1.getBits(4u32) } != 4u32) {
        let _ = vmemRelease(mem, 8192u64)
        return 3i32
    }

    // 2. u32 rowBits * recordNum overflow: recordNum = 0x10000000 (tag=15 + u32), all other fields = 0 (tag=0).
    // Bits layout: [0..3]=15, [4..35]=0x10000000, [36..]=0 -> rowBits=32, 32 * 0x10000000 = 0x200000000 bits = 0x40000000 bytes.
    let tblAddr = mem
    rawWriteU64(tblAddr, 0u64)
    rawWriteU64(tblAddr + 8u64, 0u64)
    rawWriteU8(tblAddr, 0x0Fu8)        // tag=15 (bits 0..3), low 4 bits of recordNum = 0 (bits 4..7)
    rawWriteU8(tblAddr + 4u64, 0x01u8) // bit 32 set => (0x10000000 << 4) = 0x1_0000_0000 -> byte 4 bit 0!
    let tbl = unsafe {
        StackMapTableView.decode(BitsCursor(CPointer<UInt8>() + Int64(tblAddr), 0u32), STACKMAP_FORMAT_PURE, false)
    }
    if (tbl.recordNum != 0x1000_0000u32 || tbl.rowBitsLen != 32u32) {
        let _ = vmemRelease(mem, 8192u64)
        return 4i32
    }
    let deltaBytes = UInt64(tbl.nextTable.addr.toUIntNative()) - UInt64(tbl.data.addr.toUIntNative())
    if (deltaBytes != 0x4000_0000u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 5i32
    }

    // 3. getDerivedPtrRows with totalDerivedRows == 0xFFFFFFFF must return 0 (no wrap).
    var emptyTbl = StackMapTableView()
    if (unsafe { emptyTbl.getDerivedPtrRows(1u32, 0xFFFF_FFFFu32) } != 0u32) {
        let _ = vmemRelease(mem, 8192u64)
        return 6i32
    }

    // 4. WAH run-length bomb: isLiteral=0 (bit 0), ones=1 (bit 1), tag=15 (bits 2..5), run=0xFFFFFFFF (bits 6..37).
    let wahAddr = mem + 64u64
    rawWriteU64(wahAddr, 0x0000_003F_FFFF_FFFEu64)
    var s = StackSlotStream()
    s.bits = BitsCursor(unsafe { CPointer<UInt8>() + Int64(wahAddr) }, 0u32)
    s.slotCursor = 0x1000_0000
    s.wordBytes = 8
    s.remaining = 38u32
    s.compressed = true
    if (unsafe { s.nextSlotAddr() } != 0) {
        let _ = vmemRelease(mem, 8192u64)
        return 7i32
    }

    let _ = vmemRelease(mem, 8192u64)
    return 0i32
}

globalAsm(#"
    .text
    .globl test_call_safepoint_with_zf_cf
    .type test_call_safepoint_with_zf_cf, @function
test_call_safepoint_with_zf_cf:
    xor eax, eax
    stc
    call cj_safepoint_poll_trampoline
    pushfq
    pop rax
    ret
    .size test_call_safepoint_with_zf_cf, .-test_call_safepoint_with_zf_cf
"#)

@FastNative
foreign func test_call_safepoint_with_zf_cf(): UInt64

var g_spCapturedRflags: UInt64 = 0u64
var g_flagRaceReady: UInt32 = 0u32
var g_flagRaceGo: UInt32 = 0u32
var g_flagInitWins: UInt32 = 0u32
var g_flagFiniWins: UInt32 = 0u32

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spRflagsHandler(framePtr: CPointer<CjSafepointFrame>, _: UInt64): Unit {
    let f = unsafe { framePtr.read() }
    g_spCapturedRflags = f.rflags
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func flagRaceWorker(mode: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_flagRaceReady) }, 1u32)
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_flagRaceGo) }) == 0u32) {
        cpuPause()
    }
    if (mode == 0u64) {
        if (rtApiLiveSetRuntimeInitFlag() == RT_E_OK) {
            let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_flagInitWins) }, 1u32)
        }
    } else {
        if (rtApiLiveSetRuntimeFiniFlag() == RT_E_OK) {
            let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_flagFiniWins) }, 1u32)
        }
    }
    return 0u64
}

// Safepoint RFLAGS preservation, ABI struct sizes, time/stack overflow guards,
// and concurrent CAS exclusion on init/fini lifecycle flags:
//  - x86-64 safepoint RFLAGS preservation (entry ZF=1/CF=1 captured and restored)
//  - CjContext/CjSafepointFrame cross-target struct sizes
//  - rtApiParseTimeFromEnv nanosecond saturation, rtC2nTryGrowStack wrap guard
//  - rtSelectMnCoStackKB API forwarding & !imgStackGrow 8 MiB floor
//  - calculateArrayByteSize cap < headerBytes guard
//  - Concurrent CAS exclusion on rtApiLiveSetRuntimeInitFlag / FiniFlag
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func safepointRflagsAndLifecycleGuards(): Int32 {
    // 1. ABI struct sizes
    if (UInt64(sizeOf<CjContextX64>()) != 80u64) { return 1i32 }
    if (UInt64(sizeOf<CjContextA64>()) != 192u64) { return 2i32 }
    if (UInt64(sizeOf<CjContextWin64>()) != 256u64) { return 3i32 }
    if (UInt64(sizeOf<CjSafepointFrameX64>()) != 384u64) { return 4i32 }
    if (UInt64(sizeOf<CjSafepointFrameA64>()) != 784u64) { return 5i32 }

    // 2. Live x86-64 safepoint RFLAGS preservation (ZF=bit6=0x40, CF=bit0=0x01)
    g_spCapturedRflags = 0u64
    asmSetSafepointHandler(spRflagsHandler)
    let afterRflags = unsafe { test_call_safepoint_with_zf_cf() }
    if ((g_spCapturedRflags & 0x41u64) != 0x41u64) { return 6i32 }
    if ((afterRflags & 0x41u64) != 0x41u64) { return 7i32 }

    // 3. Nanosecond overflow saturation in rtApiParseTimeFromEnv
    var sBuf: VArray<UInt8, $16> = [49,56,52,52,54,55,52,52,48,55,52,115,0,0,0,0] // "18446744074s"
    if (rtApiParseTimeFromEnv(UInt64(unsafe { CPointer<UInt8>(inout sBuf).toUIntNative() })) != 0xFFFF_FFFF_FFFF_FFFFu64) {
        return 8i32
    }
    var msBuf: VArray<UInt8, $20> = [49,56,52,52,54,55,52,52,48,55,51,55,49,48,109,115,0,0,0,0] // "18446744073710ms"
    if (rtApiParseTimeFromEnv(UInt64(unsafe { CPointer<UInt8>(inout msBuf).toUIntNative() })) != 0xFFFF_FFFF_FFFF_FFFFu64) {
        return 9i32
    }
    var usBuf: VArray<UInt8, $24> = [49,56,52,52,54,55,52,52,48,55,51,55,48,57,53,53,50,117,115,0,0,0,0,0] // "18446744073709552us"
    if (rtApiParseTimeFromEnv(UInt64(unsafe { CPointer<UInt8>(inout usBuf).toUIntNative() })) != 0xFFFF_FFFF_FFFF_FFFFu64) {
        return 10i32
    }

    // 4. rtC2nTryGrowStack addition wrap guard
    if (unsafe { rtC2nTryGrowStack(65536u64, 0xFFFF_FFFF_FFFF_FFF0u64) } != 0u64) { return 11i32 }

    // 5. rtSelectMnCoStackKB: API coStackSize forwarded & !imgStackGrow 8 MiB floor
    if (rtSelectMnCoStackKB(0u64, 0u64, 256u64, true, false) != 256u64) { return 12i32 }
    if (rtSelectMnCoStackKB(1u64, 0u64, 0u64, false, false) != 8192u64) { return 13i32 }
    if (rtSelectMnCoStackKB(0u64, 0u64, 256u64, false, false) != 8192u64) { return 14i32 }

    // 6. calculateArrayByteSize cap < headerBytes underflow guard
    if (calculateArrayByteSize(1, 8u32, 8u64) != 8u64) { return 15i32 }
    if (calculateArrayByteSize(0, 0u32, 8u64) != 8u64) { return 16i32 }

    // 7. Concurrent CAS race on rtApiLiveSetRuntimeInitFlag & rtApiLiveSetRuntimeFiniFlag
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceReady) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceGo) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagInitWins) }, 0u32)
    var tids = VArray<UInt64, $4>(repeat: 0u64)
    var i = 0i64
    while (i < 4) {
        if (unsafe { pthread_create(CPointer<UInt64>(inout tids) + i, 0u64, flagRaceWorker, 0u64) } != 0i32) {
            return 17i32
        }
        i += 1
    }
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_flagRaceReady) }) < 4u32) { cpuPause() }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceGo) }, 1u32)
    i = 0i64
    while (i < 4) {
        let _ = unsafe { pthread_join(tids[i], 0u64) }
        i += 1
    }
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_flagInitWins) }) != 1u32) { return 18i32 }

    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceReady) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceGo) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagFiniWins) }, 0u32)
    i = 0i64
    while (i < 4) {
        if (unsafe { pthread_create(CPointer<UInt64>(inout tids) + i, 0u64, flagRaceWorker, 1u64) } != 0i32) {
            return 19i32
        }
        i += 1
    }
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_flagRaceReady) }) < 4u32) { cpuPause() }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_flagRaceGo) }, 1u32)
    i = 0i64
    while (i < 4) {
        let _ = unsafe { pthread_join(tids[i], 0u64) }
        i += 1
    }
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_flagFiniWins) }) != 1u32) { return 20i32 }
    return 0i32
}

@C
func addPendingSignals(table: UInt64): UInt64 {
    var i = 0u32
    while (i < 100000u32) {
        let _ = rtSigPendingAdd(table, 1i32)
        i += 1u32
    }
    return 0u64
}

@C
func pendingSignalRace(): Int32 {
    let table = UInt64(unsafe { CPointer<UInt8>(inout g_sigPending).toUIntNative() })
    let low = liveU32Ptr(table + 4u64)
    let high = liveU32Ptr(table + 8u64)

    // Force the exact read -> add -> failed CAS interleaving. Also check
    // a competing consumer draining the slot between the read and CAS.
    atomicStoreReleaseU32(low, 1u32)
    let sample = atomicLoadAcquireU32(low)
    let _ = rtSigPendingAdd(table, 1i32)
    if (!atomicTryDecrementU32(low, sample) || atomicLoadAcquireU32(low) != 1u32) { return 1i32 }
    if (rtSigPendingTake(table, 1i32) != 1i32 || atomicTryDecrementU32(low, sample) ||
        atomicLoadAcquireU32(low) != 0u32) { return 2i32 }

    // The initial reserve guarantees a nonempty low slot throughout every
    // scan, even if the producer does not run until after the final take.
    atomicStoreReleaseU32(low, 100001u32)
    atomicStoreReleaseU32(high, 1u32)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, addPendingSignals, table) } != 0i32) {
        return 3i32
    }
    var i = 0u32
    while (i < 100000u32) {
        if ((i & 1u32) == 0u32) {
            if (rtSigPendingTake(table, 1i32) != 1i32) { return 4i32 }
        } else if ((i & 2u32) == 0u32) {
            if (rtSigPendingTake(table, 2i32) != 1i32) { return 5i32 }
        } else if (testTakePendingSignal() != 1i32) { return 6i32 }
        i += 1u32
    }
    if (unsafe { pthread_join(tid, 0u64) } != 0i32 || atomicLoadAcquireU32(low) != 100001u32 ||
        atomicLoadAcquireU32(high) != 1u32) { return 7i32 }

    atomicStoreReleaseU32(low, 0x7FFF_FFFFu32)
    if (rtSigPendingAdd(table, 1i32) != 0x7FFF_FFFFu64 || rtSigPendingTake(table, 2i32) != 1i32 ||
        atomicLoadAcquireU32(low) != 0x7FFF_FFFFu32) { return 8i32 }
    atomicStoreReleaseU32(low, 0xFFFF_FFFFu32)
    if (rtSigPendingAdd(table, 1i32) != 0xFFFF_FFFFu64 || testTakePendingSignal() != 1i32 ||
        atomicLoadAcquireU32(low) != 0xFFFF_FFFEu32) { return 9i32 }
    atomicStoreReleaseU32(low, 0u32)
    if (testTakePendingSignal() != 2i32 || rtSigPendingTake(table, 2i32) != -1i32) { return 10i32 }
    return 0i32
}

@OverflowWrapping
func bufContains(hay: UInt64, hayLen: UInt64, needle: UInt64, needleLen: UInt64): Bool {
    if (needleLen == 0u64) { return true }
    if (hayLen < needleLen) { return false }
    var i = 0u64
    let limit = hayLen - needleLen
    while (i <= limit) {
        var j = 0u64
        var ok = true
        while (j < needleLen) {
            if (rawReadU8(hay + i + j) != rawReadU8(needle + j)) {
                ok = false
                break
            }
            j += 1u64
        }
        if (ok) { return true }
        i += 1u64
    }
    return false
}

// Verify dmByPrefix operator-vs-primitive disambiguation, dmNested 16-slot ring
// buffer flushing on 'L' and 'X', and rtApiLiveGetTaskRetWithTimeout deadline
// saturation and released-handle handling.
@C
@OverflowWrapping
func demanglePrefixNestedAndTimeoutSaturation(): Int32 {
    let page = vmemCommitAnon(16384u64)
    if (page == 0u64) { return 1i32 }
    let scratch = page
    let out = page + 8192u64
    let inBuf = page + 8448u64
    let patBuf = page + 8704u64

    // "_CN3pkg3fooIPixHvE" exercises dmByPrefix on "ix" ('i' is also Int32 primitive)
    // followed by 'H'. Must demangle "ix" as "[]" inside CPointer<[]>, not Int32 + reject.
    var f1a: VArray<UInt8, $18> = [
        95u8, 67u8, 78u8, 51u8, 112u8, 107u8, 103u8, 51u8, 102u8, 111u8, 111u8,
        73u8, 80u8, 105u8, 120u8, 72u8, 118u8, 69u8
    ]
    var k = 0u64
    while (k < 18u64) {
        rawWriteU8(inBuf + k, f1a[Int64(k)])
        k += 1u64
    }
    if (ehDemangle(inBuf, 18u64, 0u64, scratch, 8192u64, out) != 1u64) {
        let _ = vmemRelease(page, 16384u64)
        return 2i32
    }
    let outPtr1 = rawReadU64(out)
    let outLen1 = rawReadU64(out + 8u64)
    // Expect "CPointer<[]>" in demangled output.
    var pat1: VArray<UInt8, $12> = [67u8, 80u8, 111u8, 105u8, 110u8, 116u8, 101u8, 114u8, 60u8, 91u8, 93u8, 62u8]
    k = 0u64
    while (k < 12u64) {
        rawWriteU8(patBuf + k, pat1[Int64(k)])
        k += 1u64
    }
    if (!bufContains(outPtr1, outLen1, patBuf, 12u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 3i32
    }
    // Also check "cl" -> "()" ('c' is Rune primitive) and "ne" -> "!=" ('n' is Nothing primitive).
    rawWriteU8(inBuf + 13u64, 99u8)
    rawWriteU8(inBuf + 14u64, 108u8)
    if (ehDemangle(inBuf, 18u64, 0u64, scratch, 8192u64, out) != 1u64) {
        let _ = vmemRelease(page, 16384u64)
        return 4i32
    }
    rawWriteU8(patBuf + 9u64, 40u8)
    rawWriteU8(patBuf + 10u64, 41u8)
    if (!bufContains(rawReadU64(out), rawReadU64(out + 8u64), patBuf, 12u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 5i32
    }
    rawWriteU8(inBuf + 13u64, 110u8)
    rawWriteU8(inBuf + 14u64, 101u8)
    if (ehDemangle(inBuf, 18u64, 0u64, scratch, 8192u64, out) != 1u64) {
        let _ = vmemRelease(page, 16384u64)
        return 6i32
    }
    rawWriteU8(patBuf + 9u64, 33u8)
    rawWriteU8(patBuf + 10u64, 61u8)
    if (!bufContains(rawReadU64(out), rawReadU64(out + 8u64), patBuf, 12u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 7i32
    }

    // 16 nested components ('a'..'p') followed by 17th component 'L0' (lambda) or 'Xl' (extend).
    // Must flush slots[0..15] instead of silently dropping components 0..15.
    // Prefix: "_CN3pkg" (7 bytes) + 16 * ("1" + ('a'+i)) (32 bytes) + "L0E" (3 bytes) = 42 bytes.
    var pfx: VArray<UInt8, $7> = [95u8, 67u8, 78u8, 51u8, 112u8, 107u8, 103u8]
    k = 0u64
    while (k < 7u64) {
        rawWriteU8(inBuf + k, pfx[Int64(k)])
        k += 1u64
    }
    var c = 0u64
    while (c < 16u64) {
        rawWriteU8(inBuf + 7u64 + c * 2u64, 49u8)
        rawWriteU8(inBuf + 8u64 + c * 2u64, UInt8(97u64 + c))
        c += 1u64
    }
    rawWriteU8(inBuf + 39u64, 76u8) // 'L'
    rawWriteU8(inBuf + 40u64, 95u8) // '_' (dmNumber -> 0 => "lambda.0")
    rawWriteU8(inBuf + 41u64, 69u8) // 'E'
    if (ehDemangle(inBuf, 42u64, 0u64, scratch, 8192u64, out) != 1u64) {
        let _ = vmemRelease(page, 16384u64)
        return 8i32
    }
    let outL = rawReadU64(out)
    let lenL = rawReadU64(out + 8u64)
    // Expect both "a::b::" and "lambda.0" present.
    var patAB: VArray<UInt8, $6> = [97u8, 58u8, 58u8, 98u8, 58u8, 58u8]
    var patLam: VArray<UInt8, $8> = [108u8, 97u8, 109u8, 98u8, 100u8, 97u8, 46u8, 48u8]
    k = 0u64
    while (k < 6u64) { rawWriteU8(patBuf + k, patAB[Int64(k)]); k += 1u64 }
    if (!bufContains(outL, lenL, patBuf, 6u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 9i32
    }
    k = 0u64
    while (k < 8u64) { rawWriteU8(patBuf + k, patLam[Int64(k)]); k += 1u64 }
    if (!bufContains(outL, lenL, patBuf, 8u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 10i32
    }

    // 17th component 'Xl' (extend Int64)
    rawWriteU8(inBuf + 39u64, 88u8)  // 'X'
    rawWriteU8(inBuf + 40u64, 108u8) // 'l' (Int64)
    rawWriteU8(inBuf + 41u64, 69u8)  // 'E'
    if (ehDemangle(inBuf, 42u64, 0u64, scratch, 8192u64, out) != 1u64) {
        let _ = vmemRelease(page, 16384u64)
        return 11i32
    }
    let outX = rawReadU64(out)
    let lenX = rawReadU64(out + 8u64)
    k = 0u64
    while (k < 6u64) { rawWriteU8(patBuf + k, patAB[Int64(k)]); k += 1u64 }
    if (!bufContains(outX, lenX, patBuf, 6u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 12i32
    }
    var patI64: VArray<UInt8, $5> = [73u8, 110u8, 116u8, 54u8, 52u8]
    k = 0u64
    while (k < 5u64) { rawWriteU8(patBuf + k, patI64[Int64(k)]); k += 1u64 }
    if (!bufContains(outX, lenX, patBuf, 5u64)) {
        let _ = vmemRelease(page, 16384u64)
        return 13i32
    }

    // rtApiSaturatingDeadline must saturate to !0u64 instead of wrapping under @OverflowWrapping.
    if (rtApiSaturatingDeadline(0x8000_0000_0000_0001u64, 0x7FFF_FFFF_FFFF_FFFFi64) != !0u64) {
        let _ = vmemRelease(page, 16384u64)
        return 14i32
    }
    if (rtApiSaturatingDeadline(0xFFFF_FFFF_FFFF_FF00u64, 0x200i64) != !0u64) {
        let _ = vmemRelease(page, 16384u64)
        return 15i32
    }
    if (rtApiSaturatingDeadline(1000u64, 500i64) != 1500u64) {
        let _ = vmemRelease(page, 16384u64)
        return 16i32
    }

    // Live rtApiLiveGetTaskRetWithTimeout: TASK_STATE_RELEASED returns RT_E_ARGS,
    // TASK_STATE_DONE returns RT_E_OK with payload, TASK_STATE_WAITING times out cleanly.
    g_ctrlSlabAddr = vmemCommitAnon(RT_CTRL_SLAB_BYTES)
    unsafe { rtApiCounterPtr(CNT_INITIALIZED).write(1u64) }
    let handle = rtApiTaskSlotAlloc(1u64, 0u64)
    if (handle == 0u64) {
        let _ = vmemRelease(page, 16384u64)
        return 17i32
    }
    var retVal = 0u64
    let retPtr = UInt64(unsafe { CPointer<UInt64>(inout retVal).toUIntNative() })
    atomicStoreReleaseU32(liveU32Ptr(handle + TSOFF_STATE), TASK_STATE_WAITING)
    if (rtApiLiveGetTaskRetWithTimeout(handle, retPtr, 1_000_000i64) != RT_E_TIMEOUT) {
        let _ = vmemRelease(page, 16384u64)
        return 18i32
    }
    atomicStoreReleaseU32(liveU32Ptr(handle + TSOFF_STATE), TASK_STATE_RELEASED)
    if (rtApiLiveGetTaskRetWithTimeout(handle, retPtr, 10_000_000i64) != RT_E_ARGS) {
        let _ = vmemRelease(page, 16384u64)
        return 19i32
    }
    rawWriteU64(handle + TSOFF_RES, 0x1234_5678u64)
    atomicStoreReleaseU32(liveU32Ptr(handle + TSOFF_STATE), TASK_STATE_DONE)
    if (rtApiLiveGetTaskRetWithTimeout(handle, retPtr, 10_000_000i64) != RT_E_OK || retVal != 0x1234_5678u64) {
        let _ = vmemRelease(page, 16384u64)
        return 20i32
    }
    let _ = vmemRelease(page, 16384u64)
    return 0i32
}

// A buffer too small for the "Ki"/"Mi" prefix must not
// receive the bare unit, which would read as 500B instead of 500KiB.
@C
func prettyOrderPrefixBufferBounds(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let unit = page
    let out = page + 64u64
    rawWriteU8(unit, 66u8) // "B"
    var rc = 0i32
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(512000u64, unit, out, 5u64) != 3u64 || rawReadU64(out) != 0x0000000000303035u64) { rc = 2i32 } // "500"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(512000u64, unit, out, 6u64) != 5u64 || rawReadU64(out) != 0x000000694b303035u64) { rc = 3i32 } // "500Ki"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(512000u64, unit, out, 7u64) != 6u64 || rawReadU64(out) != 0x000042694b303035u64) { rc = 4i32 } // "500KiB"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(500u64, unit, out, 5u64) != 4u64 || rawReadU64(out) != 0x0000000042303035u64) { rc = 5i32 } // "500B"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(512000u64, unit, out, 4u64) != 3u64 || rawReadU64(out) != 0x0000000000303035u64) { rc = 6i32 } // "500"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(524288000u64, unit, out, 5u64) != 3u64 || rawReadU64(out) != 0x0000000000303035u64) { rc = 7i32 } // "500"
    rawWriteU64(out, 0u64)
    if (rtApiFormatPrettyOrderInfo(524288000u64, unit, out, 16u64) != 6u64 || rawReadU64(out) != 0x000042694d303035u64) { rc = 8i32 } // "500MiB"
    let _ = vmemRelease(page, 4096u64)
    return rc
}

// Exhausted scratch slots must not turn a number into "0".
@C
func prettyU64ExhaustedScratch(): Int32 {
    let page = vmemCommitAnon(4096u64)
    let slab = apiLiveSlab()
    if (page == 0u64 || slab == 0u64) { return 1i32 }
    let m0 = rawReadU64(slab + LOFF_SCRATCH_MASK0)
    let m1 = rawReadU64(slab + LOFF_SCRATCH_MASK1)
    rawWriteU64(slab + LOFF_SCRATCH_MASK0, !0u64)
    rawWriteU64(slab + LOFF_SCRATCH_MASK1, !0u64)
    let n = rtApiFormatPrettyU64(12345678u64, page, 64u64)
    let maxLen = rtApiFormatPrettyU64(!0u64, page + 64u64, 64u64)
    let zeroLen = rtApiFormatPrettyU64(0u64, page + 128u64, 64u64)
    let kept = rawReadU64(slab + LOFF_SCRATCH_MASK0) == !0u64 && rawReadU64(slab + LOFF_SCRATCH_MASK1) == !0u64
    rawWriteU64(slab + LOFF_SCRATCH_MASK0, m0)
    rawWriteU64(slab + LOFF_SCRATCH_MASK1, m1)
    // "12,345,678"
    if (n != 10u64 || rawReadU64(page) != 0x362C3534332C3231u64 || rawReadU8(page + 8u64) != 55u8 ||
        rawReadU8(page + 9u64) != 56u8 || rawReadU8(page + 10u64) != 0u8) { return 2i32 }
    // "18,446,744,073,709,551,615"
    if (maxLen != 26u64 || rawReadU64(page + 64u64) != 0x372C3634342C3831u64 || rawReadU8(page + 89u64) != 53u8 ||
        rawReadU8(page + 90u64) != 0u8) { return 3i32 }
    if (zeroLen != 1u64 || rawReadU8(page + 128u64) != 48u8 || rawReadU8(page + 129u64) != 0u8) { return 4i32 }
    let _ = vmemRelease(page, 4096u64)
    return if (kept) { 0i32 } else { 5i32 }
}

// A positive number needs at least one non-zero digit.
@C
func parsePosNumberRejectsZero(): Int32 {
    var word = 0u64
    let p = UInt64(unsafe { CPointer<UInt64>(inout word).toUIntNative() })
    rawWriteU64(p, 0x302Bu64) // "+0"
    if (rtApiIsPosNumber(p, 2u64) || rtApiIsPosNumber(p, 1u64)) { return 1i32 }
    rawWriteU64(p, 0x303030u64) // "000"
    if (rtApiIsPosNumber(p, 1u64) || rtApiIsPosNumber(p, 2u64) || rtApiIsPosNumber(p, 3u64)) { return 2i32 }
    rawWriteU64(p, 0x3030302Bu64) // "+000"
    if (rtApiIsPosNumber(p, 4u64)) { return 3i32 }
    rawWriteU64(p, 0x30312Bu64) // "+10"
    if (!rtApiIsPosNumber(p, 3u64) || !rtApiIsPosNumber(p, 2u64)) { return 4i32 }
    rawWriteU64(p, 0x373030u64) // "007"
    if (!rtApiIsPosNumber(p, 3u64)) { return 5i32 }
    rawWriteU64(p, 0x783031u64) // "10x"
    if (rtApiIsPosNumber(p, 3u64)) { return 6i32 }
    return 0i32
}

// Verify RunCJTaskWithLocal validates arguments before reserving a slot and
// recycles the task slot and runtime ref when CJThread creation fails.
@C
func taskLocalPublishFailureRecycle(): Int32 {
    let sch = testSchedule()
    g_runtimeUsers = 1u32
    g_ctrlSlabAddr = vmemCommitAnon(RT_CTRL_SLAB_BYTES)
    if (g_ctrlSlabAddr == 0u64) { return 1i32 }
    unsafe { rtApiCounterPtr(CNT_INITIALIZED).write(1u64) }
    let slab = apiLiveSlab()

    var key = 0xDEADBEEFu32
    let keyAddr = UInt64(unsafe { CPointer<UInt32>(inout key).toUIntNative() })
    if (rtApiLiveCJThreadKeyCreate(keyAddr, 0u64) != 0i32 || key != 0u32) { return 2i32 }

    var entry = VArray<UInt64, $2>(repeat: 0u64)
    let entryAddr = UInt64(unsafe { CPointer<UInt64>(inout entry).toUIntNative() })
    if (rtApiRunTaskWithLocalPure(1u64, 0u64, sch, true, entryAddr, -1i32) != 0u64) { return 3i32 }
    if (rtApiRunTaskWithLocalPure(1u64, 0u64, sch, true, 0u64, 1i32) != 0u64) { return 4i32 }
    rawWriteU32(entryAddr, 1u32)
    rawWriteU64(entryAddr + 8u64, 0x1234u64)
    if (rtApiRunTaskWithLocalPure(1u64, 0u64, sch, true, entryAddr, 1i32) != 0u64) { return 5i32 }
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 0u64 || g_runtimeUsers != 1u32) { return 6i32 }

    rawWriteU32(entryAddr, key)
    rawWriteU64(entryAddr + 8u64, 0xABCDu64)
    failAllocation = 1i32
    if (rtApiRunTaskWithLocalPure(1u64, 0u64, sch, true, entryAddr, 1i32) != 0u64 || failAllocation != 0i32) {
        return 7i32
    }
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 0u64 || g_runtimeUsers != 1u32) { return 8i32 }

    let slot = rtApiRunTaskWithLocalPure(1u64, 0u64, sch, true, entryAddr, 1i32)
    if (slot == 0u64 || g_runtimeUsers != 2u32) { return 9i32 }
    let _ = rtApiLiveReleaseHandle(slot)
    let _ = rtApiTaskSlotComplete(slot, 0u64)
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 0u64) { return 10i32 }
    return 0i32
}

@FastNative
foreign func pthread_mutex_trylock(mutex: UInt64): Int32
@FastNative
foreign func pthread_mutex_unlock(mutex: UInt64): Int32

// Without the descriptor manager there is no usable default schedule, so nothing may be published.
@C
func fdManagerCreateFailure(): Int32 {
    failSize = 2088u64
    if (testSchedule() != 0u64) { return 1 }
    if (g_schedManagerAbi.words[0] != 0u64 || g_schedManagerAbi.words[1] != 0u64 ||
        g_schedManagerAbi.words[52] != 0u64) { return 2 }
    failSize = 0u64
    let sch = testSchedule()
    if (sch == 0u64 || g_schedManagerAbi.words[1] != sch) { return 3 }
    let manager = g_schedManagerAbi.words[52]
    if (manager == 0u64) { return 4 }
    if (unsafe { pthread_mutex_trylock(manager) } != 0i32 || unsafe { pthread_mutex_trylock(manager) } == 0i32) { return 5 }
    return unsafe { pthread_mutex_unlock(manager) }
}

@C
func recursiveLockCreate(): Int32 {
    if (schedLiveScheduleRecursiveLockCreate(0u64) == 0i32) { return 1 }
    var storage = VArray<UInt64, $16>(repeat: 0u64)
    let mutex = UInt64(unsafe { CPointer<UInt64>(inout storage).toUIntNative() })
    if (schedLiveScheduleRecursiveLockCreate(mutex) != 0i32) { return 2 }
    if (unsafe { pthread_mutex_trylock(mutex) } != 0i32) { return 3 }
    return unsafe { pthread_mutex_trylock(mutex) }
}
