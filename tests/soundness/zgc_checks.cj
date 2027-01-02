package rt_zgc_cycle

import rt_asm.{asmRtRootSlot, RT_ROOT_SLOT_EH_TABLE}
import rt_mem.{atomicLoadAcquireU32, atomicLoadAcquireU64, atomicStoreReleaseU32, atomicStoreReleaseU64, cpuPause, futexMutexLock, futexMutexUnlock}
import rt_sys.{
    vmemCommitAnon, vmemRelease, KernelTimespec, sysNanosleep,
    osAddrWaitTimed32, SYS_ETIMEDOUT, sysSyscall2, sysRead, sysClose,
    sysMmap, sysMemfdCreate, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS,
    sysMadvise, VMEM_MADV_HUGEPAGE, VMEM_MAP_SHARED, VMEM_MAP_FIXED, VMEM_MAP_POPULATE
}
import rt_obj.{
    TI64_TYPE_OFFSET, TI64_INSTANCE_SIZE_OFFSET, TI64_SOURCE_GENERIC_OFFSET,
    TI64_FLAG_OFFSET, TI64_GCTIB_OFFSET, TI64_SUPER_OFFSET,
    TYPE_KIND_RAWARRAY, TYPE_KIND_CLASS, TYPE_KIND_STRUCT, TYPE_KIND_UINT64,
    TYPE_FLAG_HAS_REF_FIELD, GCTIB_INLINE_SIGN_BIT, ARRAY_HEADER_SIZE, OBJECT_HEADER_SIZE
}
import rt_sched.{
    schedLiveMccSetCurrentCJThreadObject, schedLiveMccGetCurrentCJThreadObject,
    schedLiveReleaseFallbackTlsSlot
}
import rt_zgc.{
    zU64ToBytePtr, zMarkTlsIsEmpty, zMarkStripeSetPopulation,
    zMarkStripeSetCreate, zMarkStripeSetDestroy, zMarkTlsCreate, zMarkTlsDestroy,
    zMarkTlsPush, zMarkTlsPop, zMarkTlsFlush, ZMarkStackEntry, Z_MARK_STACK_FIRST_CAPACITY,
    zMarkPrefetchRingSwap, zMarkPrefetchRingTake,
    zGlobalsClearHeapRanges, zGlobalsPublishHeapRange, Z_MAX_VIRTUAL_RESERVATIONS,
    zGlobalsIsHeapAddress, Z_POINTER_REMEMBERED_MASK, ZAddress, ZAddressUnsafe, ZPointer, ZOffset,
    ZColorState, ZForwarding, zU64ToU64Ptr, zU64ToForwardingPtr,
    Z_PAGE_TYPE_SMALL, Z_PAGE_TYPE_LARGE, Z_PAGE_AGE_OLD, Z_GRANULE_SIZE
}

var g_dedupTestTi: UInt64 = 0u64
var g_dedupTestCand: UInt64 = 0u64
var g_dedupTestStarted: UInt32 = 0u32

@C
func dedupForeignWorker(_: UInt64): UInt64 {
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dedupTestStarted) }, 1u32)
    return zMccStringDedupCanonical(g_dedupTestTi, g_dedupTestCand)
}

// Regression test for Bug 1: ZRS_DEDUP_LOCK vs zRegistryLock AB-BA deadlock.
// An unattached OS thread hitting string dedup during active mark must resolve
// its mutator before taking ZRS_DEDUP_LOCK so a GC pause holding zRegistryLock
// can acquire ZRS_DEDUP_LOCK without deadlocking.
@C
@OverflowWrapping
func dedupLockOrder(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    let s = zRtStatePeek()
    if (h == 0u64 || s == 0u64) { return 1i32 }

    // Minimal byte RawArray TypeInfo (elemSize = 1).
    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 1u64)

    let a = zMccNewArray(ti, 8)
    let b = zMccNewArray(ti, 8)
    if (a == 0u64 || b == 0u64 || a == b) { return 3i32 }
    zSt(a + UInt64(ARRAY_HEADER_SIZE), 0x6b6f2d7075646564u64)
    zSt(b + UInt64(ARRAY_HEADER_SIZE), 0x6b6f2d7075646564u64)

    // Populate dedup table with `a`.
    if (zMccStringDedupCanonical(ti, a) != a) { return 4i32 }

    // Simulate active mark pause holding zRegistryLock(s) before ZRS_DEDUP_LOCK.
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_MARK)
    g_dedupTestTi = ti
    g_dedupTestCand = b
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dedupTestStarted) }, 0u32)

    futexMutexLock(zRegistryLock(s))
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, dedupForeignWorker, 0u64) } != 0i32) {
        futexMutexUnlock(zRegistryLock(s))
        return 5i32
    }
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dedupTestStarted) }) == 0u32) {
        cpuPause()
    }
    // Give the unattached thread time to reach the lock acquisition boundary.
    var ts = KernelTimespec.fromNanos(20_000_000u64)
    var rem = KernelTimespec()
    let _ = unsafe { sysNanosleep(CPointer<KernelTimespec>(inout ts), CPointer<KernelTimespec>(inout rem)) }

    // Mirror zClearWeakReferences: acquire ZRS_DEDUP_LOCK while holding zRegistryLock.
    zRtLock(s, ZRS_DEDUP_LOCK)
    zRtUnlock(s, ZRS_DEDUP_LOCK)
    futexMutexUnlock(zRegistryLock(s))

    var ret = 0u64
    let retPtr = UInt64(unsafe { CPointer<UInt64>(inout ret).toUIntNative() })
    if (unsafe { pthread_join(tid, retPtr) } != 0i32) { return 6i32 }
    if (ret != a) { return 7i32 }
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

var g_shutState: UInt64 = 0u64
var g_shutEpoch: UInt32 = 0u32
var g_shutReady: UInt32 = 0u32
var g_shutResult: UInt32 = 0u32

@C
func shutdownFutexProbe(_: UInt64): UInt64 {
    let s = g_shutState
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    let runPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_RUNNING))
    let epoch = g_shutEpoch
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_shutReady) }, 1u32)
    // Wait until zRuntimeHeapShutdown has published ZRS_RUNNING == 0.
    while (atomicLoadAcquireU32(runPtr) != 0u32) {
        cpuPause()
    }
    // A waiter that missed the wake-all before entering osAddrWait32 must observe
    // an incremented ZRS_PENDING_FUTEX epoch and return immediately (not ETIMEDOUT).
    let after = atomicLoadAcquireU32(futexPtr)
    var ts = KernelTimespec.fromNanos(150_000_000u64)
    let rc = unsafe { osAddrWaitTimed32(futexPtr, epoch, CPointer<KernelTimespec>(inout ts)) }
    let ok = if (after != epoch && rc != -SYS_ETIMEDOUT) { 1u32 } else { 2u32 }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_shutResult) }, ok)
    return 0u64
}

// Regression test for Bug 2: zRuntimeHeapShutdown must advance ZRS_PENDING_FUTEX
// so a waiter racing between ZRS_RUNNING check and osAddrWait32 cannot lose wakeup.
@C
func shutdownPendingFutex(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    let s = zRtStatePeek()
    if (h == 0u64 || s == 0u64) { return 1i32 }
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    g_shutState = s
    g_shutEpoch = atomicLoadAcquireU32(futexPtr)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_shutReady) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_shutResult) }, 0u32)

    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, shutdownFutexProbe, 0u64) } != 0i32) {
        return 2i32
    }
    // Bind `tid` into ZH_DRIVER so zStopDriver joins the probe thread before
    // zRuntimeHeapShutdown unmaps `s`.
    zStRel(h + ZH_DRIVER, tid)
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_shutReady) }) == 0u32) {
        cpuPause()
    }
    let _ = zRuntimeHeapShutdown()
    return if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_shutResult) }) == 1u32) { 0i32 } else { 3i32 }
}

const ROOT_RANGE_MASK: UInt64 = 0x5A5A_5A5A_5A5A_5A5Au64
const ROOT_RANGE_MAGIC: UInt64 = 0x1122_3344_5566_7788u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocAndStoreOffHeap(ti: UInt64, slot: UInt64): UInt64 {
    let obj = zMccNewObject(ti, 32u32)
    if (obj == 0u64) { return 0u64 }
    zSt(obj + 8u64, ROOT_RANGE_MAGIC)
    zSt(slot, obj)
    return obj ^ ROOT_RANGE_MASK
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scrubHelperStack(): UInt64 {
    var pad = VArray<UInt64, $32>(repeat: 0u64)
    return pad[0]
}

// Regression test for Bug 4B: registered off-heap uncolored root range (>512B sret)
// keeps referenced objects alive and repins their page across ZGC cycles.
@C
@OverflowWrapping
func sretRootRange(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }
    g_zPoisonSlab = 1u64

    let ti = vmemCommitAnon(256u64)
    let buf = vmemCommitAnon(1024u64)
    if (ti == 0u64 || buf == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    var node = VArray<UInt64, $4>(repeat: 0u64)
    let nodePtr = UInt64(unsafe { CPointer<UInt64>(inout node).toUIntNative() })
    zRuntimeRegisterRootRange(nodePtr, buf, buf + 1024u64)

    let masked = allocAndStoreOffHeap(ti, buf + 600u64)
    if (masked == 0u64) { return 3i32 }
    let _ = scrubHelperStack()

    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)

    let expected = masked ^ ROOT_RANGE_MASK
    if (zLd(buf + 600u64) != expected) { return 4i32 }
    if (zLd(expected + 8u64) != ROOT_RANGE_MAGIC) { return 5i32 }

    zRuntimeUnregisterRootRange(nodePtr)
    if (zLd(nodePtr + 16u64) != 0u64 || zLd(nodePtr + 24u64) != 0u64) { return 6i32 }
    let _ = vmemRelease(buf, 1024u64)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

// Regression test: RT_ROOT_SLOT_EH_TABLE slots for non-M:N
// carriers must be scanned during ZGC mark and repinned during relocate start.
@C
@OverflowWrapping
func ehTableZgcRoot(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }
    g_zPoisonSlab = 1u64

    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    let rootSlot = asmRtRootSlot(RT_ROOT_SLOT_EH_TABLE)
    var tbl = atomicLoadAcquireU64(rootSlot)
    let ehTableBytes = ((64u64 + 8192u64 * 896u64) + 4095u64) & !4095u64
    var owned = false
    if (tbl == 0u64) {
        tbl = vmemCommitAnon(ehTableBytes)
        if (tbl == 0u64) {
            let _ = vmemRelease(ti, 256u64)
            return 3i32
        }
        atomicStoreReleaseU64(rootSlot, tbl)
        owned = true
    }

    // Populate slot 0 as a live non-M:N carrier slot (TID=1, EX_REF at +8).
    let slot0 = tbl + 64u64
    zSt(slot0, 1u64)
    let masked = allocAndStoreOffHeap(ti, slot0 + 8u64)
    if (masked == 0u64) { return 4i32 }
    let _ = scrubHelperStack()

    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)

    let expected = masked ^ ROOT_RANGE_MASK
    var rc = 0i32
    if (zLd(slot0 + 8u64) != expected) { rc = 5i32 }
    else if (zLd(expected + 8u64) != ROOT_RANGE_MAGIC) { rc = 6i32 }

    zSt(slot0 + 8u64, 0u64)
    zSt(slot0, 0u64)
    if (owned) {
        atomicStoreReleaseU64(rootSlot, 0u64)
        let _ = vmemRelease(tbl, ehTableBytes)
    }
    let _ = vmemRelease(ti, 256u64)
    return rc
}

var g_localDeepFinCount: UInt64 = 0u64

@C
func localDeepFinalizerCb(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_localDeepFinCount = g_localDeepFinCount + 1u64
    return 0u64
}

// Regression test: >128 nested local regions grow ZLT_FRAMES, mismatched ownerFA
// never pops an outer live frame, and >4096 local finalizers grow ZLT_FIN_POOL.
@C
@OverflowWrapping
func localRegionDeepNesting(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    let finCb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = localDeepFinalizerCb
    zSt(ti + UInt64(TI64_SOURCE_GENERIC_OFFSET), UInt64(CPointer<Unit>(finCb).toUIntNative()))

    g_localDeepFinCount = 0u64
    // Push 200 nested frames (> initial 128 cap).
    var d: UInt64 = 1u64
    while (d <= 200u64) {
        let _ = zMccStartLocalRegion(0x10000u64 + d * 16u64)
        let obj = zMccNewLocalObject(ti, 32u32)
        if (obj == 0u64 || !zIsLocalAddress(obj)) {
            let _ = vmemRelease(ti, 256u64)
            return 3i32
        }
        d = d + 1u64
    }
    let bytesAt200 = zMccGetAllocatedLocalObjectSize()
    if (bytesAt200 < 200u64 * 32u64) {
        let _ = vmemRelease(ti, 256u64)
        return 4i32
    }

    // Mismatched EndLocalRegion must NOT pop the live frame 200.
    let _ = zMccEndLocalRegion(0xDEAD_BEEFu64)
    if (zMccGetAllocatedLocalObjectSize() != bytesAt200) {
        let _ = vmemRelease(ti, 256u64)
        return 5i32
    }

    // Register 4200 local finalizers (> initial 4096 cap) inside frame 200.
    var f: UInt64 = 0u64
    while (f < 4200u64) {
        let fo = zMccNewLocalFinalizer(ti, 32u32)
        if (fo == 0u64) {
            let _ = vmemRelease(ti, 256u64)
            return 6i32
        }
        let _ = zMccAddLocalFinalizer(fo)
        f = f + 1u64
    }

    // Unwind all 200 frames in LIFO order.
    d = 200u64
    while (d >= 1u64) {
        let _ = zMccEndLocalRegion(0x10000u64 + d * 16u64)
        if (d == 200u64 && g_localDeepFinCount != 4200u64) {
            let _ = vmemRelease(ti, 256u64)
            return 7i32
        }
        d = d - 1u64
    }
    if (zMccGetAllocatedLocalObjectSize() != 0u64) {
        let _ = vmemRelease(ti, 256u64)
        return 8i32
    }
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

var g_lfFinRanPrimary: UInt64 = 0u64
var g_lfFinRanLate: UInt64 = 0u64
var g_lfLateObj: UInt64 = 0u64
var g_lfUnwindFinOrder: UInt64 = 0u64
var g_lfUnwindFinCount: UInt64 = 0u64

@C
@OverflowWrapping
func localFormalGrowAndRegCb(obj: UInt64, _: UInt64, _: UInt64): UInt64 {
    if (obj == g_lfLateObj) {
        g_lfFinRanLate = g_lfFinRanLate + 1u64
        return 0u64
    }
    g_lfFinRanPrimary = g_lfFinRanPrimary + 1u64
    // Open >128 nested local regions to force ZLT_FRAMES reallocation & release
    // of the old frame buffer while outer zMccEndLocalRegion is still executing.
    var k: UInt64 = 1u64
    while (k <= 200u64) {
        let _ = zMccStartLocalRegion(0x30000u64 + k * 16u64)
        k = k + 1u64
    }
    k = 200u64
    while (k >= 1u64) {
        let _ = zMccEndLocalRegion(0x30000u64 + k * 16u64)
        k = k - 1u64
    }
    // Register a late finalizer during finalization.
    if (g_lfLateObj != 0u64) {
        let _ = zMccAddLocalFinalizer(g_lfLateObj)
    }
    return 0u64
}

@C
@OverflowWrapping
func localFormalUnwindFinCb(obj: UInt64, _: UInt64, _: UInt64): UInt64 {
    let tag = zLd(obj + 8u64)
    g_lfUnwindFinOrder = g_lfUnwindFinOrder * 10u64 + tag
    g_lfUnwindFinCount = g_lfUnwindFinCount + 1u64
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocHeapAndMaybeLocalWrite(ti: UInt64, owner: UInt64, slot: UInt64): UInt64 {
    let obj = zMccNewObject(ti, 32u32)
    if (obj == 0u64) { return 0u64 }
    zSt(obj + 8u64, ROOT_RANGE_MAGIC)
    let _ = zMccMaybeLocalWriteRef(obj, owner, slot)
    return obj ^ ROOT_RANGE_MASK
}

// Regression test for local region invariants in z_mcc_local.cj:
//  - Callee stores heap ref into caller's local object -> root survives callee
//    End (keeping heap object alive across GC) and is dropped on caller End.
//  - Finalizer opens >128 nested regions (growing/freeing old ZLT_FRAMES)
//    and registers a late finalizer -> late finalizer runs and outer End
//    completes without dereferencing stale ZLT_FRAMES.
//  - Skipped inner Ends (exception unwind) -> outer End(outerFA) cleanly
//    unwinds inner + outer frames in LIFO order while foreign End stays no-op.
@C
@OverflowWrapping
func localRegionFormalFixes(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }
    g_zPoisonSlab = 1u64

    let ti = vmemCommitAnon(256u64)
    let tiGrow = vmemCommitAnon(256u64)
    let tiUnwind = vmemCommitAnon(256u64)
    if (ti == 0u64 || tiGrow == 0u64 || tiUnwind == 0u64) { return 2i32 }

    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    zSt8(tiGrow + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(tiGrow + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    let growCb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = localFormalGrowAndRegCb
    zSt(tiGrow + UInt64(TI64_SOURCE_GENERIC_OFFSET), UInt64(CPointer<Unit>(growCb).toUIntNative()))

    zSt8(tiUnwind + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(tiUnwind + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    let unwindCb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = localFormalUnwindFinCb
    zSt(tiUnwind + UInt64(TI64_SOURCE_GENERIC_OFFSET), UInt64(CPointer<Unit>(unwindCb).toUIntNative()))

    // --- Case 1: callee stores heap ref into caller's local object ---
    let _ = zMccStartLocalRegion(0x20010u64)
    let outerObj = zMccNewLocalObject(ti, 32u32)
    if (outerObj == 0u64 || !zIsLocalAddress(outerObj)) { return 3i32 }

    let _ = zMccStartLocalRegion(0x20020u64)
    let innerObj = zMccNewLocalObject(ti, 32u32)
    let innerChunkObj = zMccNewLocalObject(ti, 4096u32)
    if (innerObj == 0u64 || innerChunkObj == 0u64) { return 4i32 }

    let maskedOuterHeap = allocHeapAndMaybeLocalWrite(ti, outerObj, outerObj + 8u64)
    let maskedInnerHeap1 = allocHeapAndMaybeLocalWrite(ti, innerObj, innerObj + 8u64)
    let maskedInnerHeap2 = allocHeapAndMaybeLocalWrite(ti, innerChunkObj, innerChunkObj + 8u64)
    if (maskedOuterHeap == 0u64 || maskedInnerHeap1 == 0u64 || maskedInnerHeap2 == 0u64) { return 5i32 }
    let _ = scrubHelperStack()

    let td = zLocalThreadData(false)
    if (td == 0u64) { return 6i32 }
    let rootsBefore = zLd(td + ZLT_ROOT_POOL)
    if (rootsBefore == 0u64 || zLd(rootsBefore) != 3u64) { return 7i32 }

    // Callee End must drop innerObj + innerChunkObj roots and preserve outerObj root.
    let _ = zMccEndLocalRegion(0x20020u64)
    let rootsAfterInner = zLd(td + ZLT_ROOT_POOL)
    if (zLd(rootsAfterInner) != 1u64) { return 8i32 }
    if (zLd(rootsAfterInner + ZLROOT_HDR_BYTES + 8u64) != outerObj + 8u64) { return 9i32 }

    // Force GC cycles: outerObj+8 must remain a live root keeping its heap target intact.
    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)
    let liveHeap = zLd(outerObj + 8u64)
    if (liveHeap == 0u64 || !zGlobalsIsHeapAddress(liveHeap)) { return 10i32 }
    if (zLd(liveHeap + 8u64) != ROOT_RANGE_MAGIC) { return 11i32 }

    // Caller End must drop outerObj root and reclaim all local bytes.
    let _ = zMccEndLocalRegion(0x20010u64)
    if (zLd(zLd(td + ZLT_ROOT_POOL)) != 0u64) { return 12i32 }
    if (zMccGetAllocatedLocalObjectSize() != 0u64) { return 13i32 }

    // --- Case 2: finalizer grows ZLT_FRAMES AND registers a late finalizer ---
    g_lfFinRanPrimary = 0u64
    g_lfFinRanLate = 0u64
    g_lfLateObj = 0u64

    let _ = zMccStartLocalRegion(0x21000u64)
    let primaryFinObj = zMccNewLocalFinalizer(tiGrow, 32u32)
    let lateFinObj = zMccNewLocalFinalizer(tiGrow, 32u32)
    if (primaryFinObj == 0u64 || lateFinObj == 0u64) { return 14i32 }
    g_lfLateObj = lateFinObj
    let _ = zMccAddLocalFinalizer(primaryFinObj)

    let framesBeforeGrow = zLd(td + ZLT_FRAMES)
    let _ = zMccEndLocalRegion(0x21000u64)
    let framesAfterGrow = zLd(td + ZLT_FRAMES)
    if (framesAfterGrow == framesBeforeGrow) { return 15i32 }
    if (g_lfFinRanPrimary != 1u64 || g_lfFinRanLate != 1u64) { return 16i32 }
    if (zLd(td + ZLT_FRAME_DEPTH) != 0u64 || zLd(td + ZLT_FIN_COUNT) != 0u64) { return 17i32 }
    if (zMccGetAllocatedLocalObjectSize() != 0u64) { return 18i32 }

    // --- Case 3: skipped inner Ends (exception unwind) -> outer End unwinds all ---
    g_lfUnwindFinOrder = 0u64
    g_lfUnwindFinCount = 0u64

    let _ = zMccStartLocalRegion(0x22010u64)
    let o0 = zMccNewLocalFinalizer(tiUnwind, 32u32)
    if (o0 == 0u64) { return 19i32 }
    zSt(o0 + 8u64, 1u64)
    let _ = zMccAddLocalFinalizer(o0)
    let _ = allocHeapAndMaybeLocalWrite(ti, o0, o0 + 16u64)

    let _ = zMccStartLocalRegion(0x22020u64)
    let o1 = zMccNewLocalFinalizer(tiUnwind, 32u32)
    if (o1 == 0u64) { return 20i32 }
    zSt(o1 + 8u64, 2u64)
    let _ = zMccAddLocalFinalizer(o1)
    let _ = allocHeapAndMaybeLocalWrite(ti, o1, o1 + 16u64)

    let _ = zMccStartLocalRegion(0x22030u64)
    let o2 = zMccNewLocalFinalizer(tiUnwind, 32u32)
    let o2Big = zMccNewLocalObject(ti, 4096u32)
    if (o2 == 0u64 || o2Big == 0u64) { return 21i32 }
    zSt(o2 + 8u64, 3u64)
    let _ = zMccAddLocalFinalizer(o2)
    let _ = allocHeapAndMaybeLocalWrite(ti, o2Big, o2Big + 8u64)

    // Foreign End must still be a no-op when frames are live.
    let bytesBeforeForeign = zMccGetAllocatedLocalObjectSize()
    let _ = zMccEndLocalRegion(0xDEAD_0001u64)
    if (zLd(td + ZLT_FRAME_DEPTH) != 3u64 || zMccGetAllocatedLocalObjectSize() != bytesBeforeForeign) {
        return 22i32
    }

    // Skip inner 0x22030 and mid 0x22020 Ends; outer End(0x22010) must unwind all 3 in LIFO order.
    let _ = zMccEndLocalRegion(0x22010u64)
    if (g_lfUnwindFinCount != 3u64 || g_lfUnwindFinOrder != 321u64) { return 23i32 }
    if (zLd(td + ZLT_FRAME_DEPTH) != 0u64 || zLd(td + ZLT_FIN_COUNT) != 0u64) { return 24i32 }
    if (zLd(zLd(td + ZLT_ROOT_POOL)) != 0u64) { return 25i32 }
    if (zMccGetAllocatedLocalObjectSize() != 0u64) { return 26i32 }

    let _ = vmemRelease(tiUnwind, 256u64)
    let _ = vmemRelease(tiGrow, 256u64)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

var g_satbHeap: UInt64 = 0u64
var g_satbObjWeak: UInt64 = 0u64
var g_satbObjNative: UInt64 = 0u64
var g_satbObjSwap: UInt64 = 0u64
var g_satbObjCas: UInt64 = 0u64
var g_satbExportHandle: UInt64 = 0u64
var g_satbSlots: UInt64 = 0u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func satbUnattachedWorker(_: UInt64): UInt64 {
    let h = g_satbHeap
    // Verify this pthread genuinely has no bound mutator (unattached path!).
    if (zRuntimeCurrentMutator(h) != 0u64) { return 1u64 }
    let cfg = zColor(h)
    let markSet = zMarkSetOf(h, 0u64)

    // 1. zMccLoadBarrierOnWeakOopFieldPreloaded (unattached -> zMarkObjectGlobal)
    let p0 = zMarkStripeSetPopulation(markSet)
    let weakColored = cfg.storeGood(ZAddress.make(g_satbObjWeak)).raw
    let _ = zMccLoadBarrierOnWeakOopFieldPreloaded(weakColored, 0u64)
    let p1 = zMarkStripeSetPopulation(markSet)
    if (p1 <= p0) { return 2u64 }

    // 2. zStoreNativeSlot (unattached -> zMarkObjectGlobal)
    let slotNative = g_satbSlots
    zStRel(slotNative, cfg.storeGood(ZAddress.make(g_satbObjNative)).raw)
    zStoreNativeSlot(h, slotNative, 0u64)
    let p2 = zMarkStripeSetPopulation(markSet)
    if (p2 <= p1) { return 3u64 }

    // 3. zMccAtomicSwapReference (unattached -> zMarkObjectGlobal)
    let slotSwap = g_satbSlots + 8u64
    zStRel(slotSwap, cfg.storeGood(ZAddress.make(g_satbObjSwap)).raw)
    let _ = zMccAtomicSwapReference(0u64, 0u64, slotSwap, 0i32)
    let p3 = zMarkStripeSetPopulation(markSet)
    if (p3 <= p2) { return 4u64 }

    // 4. zMccAtomicCompareSwapReference on static/non-heap slot (unattached -> zMarkObjectGlobal)
    let slotCas = g_satbSlots + 16u64
    zStRel(slotCas, cfg.storeGood(ZAddress.make(g_satbObjCas)).raw)
    if (!zMccAtomicCompareSwapReference(g_satbObjCas, 0u64, 0u64, slotCas, 0i32, 0i32)) { return 5u64 }
    let p4 = zMarkStripeSetPopulation(markSet)
    if (p4 <= p3) { return 6u64 }

    // 5. zMccCrossAccessBarrier (unattached -> zMarkObjectGlobal)
    let _ = zMccCrossAccessBarrier(g_satbExportHandle)
    let p5 = zMarkStripeSetPopulation(markSet)
    if (p5 <= p4) { return 7u64 }

    return 0u64
}

// Regression test: zMarkObjectGlobal marks directly into global ZMarkStripeSet
// without touching ZH_DRIVER_TLS, unattached SATB barriers (FV-14) fall back
// to zMarkObjectGlobal, and zGlobalsPublishHeapRange returns false on >100.
@C
@OverflowWrapping
func globalMarkWithoutMutator(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    zSt8(ti + UInt64(TI64_FLAG_OFFSET), 1u64) // TYPE_FLAG_HAS_REF
    zSt(ti + UInt64(TI64_GCTIB_OFFSET), 0x8000_0000_0000_0001u64)

    let obj = zMccNewObject(ti, 32u32)
    let oWeak = zMccNewObject(ti, 32u32)
    let oNative = zMccNewObject(ti, 32u32)
    let oSwap = zMccNewObject(ti, 32u32)
    let oCas = zMccNewObject(ti, 32u32)
    let oCross = zMccNewObject(ti, 32u32)
    let slots = vmemCommitAnon(4096u64)
    if (obj == 0u64 || oWeak == 0u64 || oNative == 0u64 || oSwap == 0u64 ||
        oCas == 0u64 || oCross == 0u64 || slots == 0u64) {
        let _ = vmemRelease(ti, 256u64)
        return 3i32
    }
    let expHandle = zMccCreateExportHandle(oCross)
    if (expHandle == Z_INVALID_EXPORT_HANDLE) {
        let _ = vmemRelease(slots, 4096u64)
        let _ = vmemRelease(ti, 256u64)
        return 3i32
    }
    // Advance young seq to simulate mark start so pages are markable (not allocating).
    let prevSeq = zLd(h + ZH_YOUNG_SEQ)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq + 1u64)
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_MARK)
    let driverYoungTls = zTlsOf(h + ZH_DRIVER_TLS, 0u64)
    let beforeStripes = zMarkStripeSetPopulation(zMarkSetOf(h, 0u64))
    zMarkObjectGlobal(h, obj)
    let afterStripes = zMarkStripeSetPopulation(zMarkSetOf(h, 0u64))

    // Temporarily saturate ZRS_TID_MAP so the fresh pthread's zRuntimeCurrentMutator(h) == 0u64.
    let s = zRtState()
    var k: UInt64 = 0u64
    while (k < ZRT_TID_SLOTS) {
        let entry = s + ZRS_TID_MAP + k * 16u64
        if (zLd(entry) == 0u64) {
            zStRel(entry, 0xFFFF_0000u64 + k)
        }
        k += 1u64
    }

    // Run all 5 FV-14 unattached SATB keep-alive paths on a fresh unattached pthread.
    g_satbHeap = h
    g_satbObjWeak = oWeak
    g_satbObjNative = oNative
    g_satbObjSwap = oSwap
    g_satbObjCas = oCas
    g_satbExportHandle = expHandle
    g_satbSlots = slots
    var tid = 0u64
    var workerRc = 99u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, satbUnattachedWorker, 0u64) } == 0i32) {
        let _ = unsafe { pthread_join(tid, UInt64(CPointer<UInt64>(inout workerRc).toUIntNative())) }
    }
    k = 0u64
    while (k < ZRT_TID_SLOTS) {
        let entry = s + ZRS_TID_MAP + k * 16u64
        if (zLd(entry) == 0xFFFF_0000u64 + k) {
            zStRel(entry, 0u64)
        }
        k += 1u64
    }
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq)
    let _ = vmemRelease(slots, 4096u64)

    // Must publish into global stripe set and leave driver TLS untouched.
    if (!zMarkTlsIsEmpty(driverYoungTls) || afterStripes <= beforeStripes) {
        let _ = vmemRelease(ti, 256u64)
        return 4i32
    }
    if (workerRc != 0u64) {
        let _ = vmemRelease(ti, 256u64)
        return Int32(10u64 + workerRc)
    }

    // Verify zGlobalsPublishHeapRange rejects range 101 cleanly (returns false).
    zGlobalsClearHeapRanges()
    var r: UInt64 = 0u64
    while (r < UInt64(Z_MAX_VIRTUAL_RESERVATIONS)) {
        let base = 0x1000_0000u64 + r * 0x10000u64
        if (!zGlobalsPublishHeapRange(base, base + 0x1000u64)) {
            let _ = vmemRelease(ti, 256u64)
            return 5i32
        }
        r = r + 1u64
    }
    if (zGlobalsPublishHeapRange(0x7000_0000u64, 0x7000_1000u64)) {
        let _ = vmemRelease(ti, 256u64)
        return 6i32
    }
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

// Regression test: FALLBACK_TLS_OFF_OBJ is visited & repinned by ZGC and reclaimed on release.
@C
@OverflowWrapping
func fallbackTlsZgcRoot(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }
    g_zPoisonSlab = 1u64

    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    var slotBuf = VArray<UInt64, $1>(repeat: 0u64)
    let slotPtr = UInt64(unsafe { CPointer<UInt64>(inout slotBuf).toUIntNative() })
    let masked = allocAndStoreOffHeap(ti, slotPtr)
    if (masked == 0u64) {
        let _ = vmemRelease(ti, 256u64)
        return 3i32
    }
    let _ = schedLiveMccSetCurrentCJThreadObject(zLd(slotPtr))
    zSt(slotPtr, 0u64)
    let _ = scrubHelperStack()

    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)

    let expected = masked ^ ROOT_RANGE_MASK
    var rc = 0i32
    if (schedLiveMccGetCurrentCJThreadObject() != expected) { rc = 4i32 }
    else if (zLd(expected + 8u64) != ROOT_RANGE_MAGIC) { rc = 5i32 }

    schedLiveReleaseFallbackTlsSlot()
    if (rc == 0i32 && schedLiveMccGetCurrentCJThreadObject() != 0u64) { rc = 6i32 }
    let _ = vmemRelease(ti, 256u64)
    return rc
}

// Regression test for ZGC remset 3-cycle epoch-aliasing bug:
// zRememberPromotedFields must recolor non-young fields (setting both remembered
// bits) and raw nulls so a pre-RelocateStart one-epoch color cannot alias as
// store-good two young cycles later and bypass zPreStore.
@C
@OverflowWrapping
func zgcPromotedRemsetEpochAlias(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 1u64)
    if (h == 0u64) { return 1i32 }
    zSetDynamicTenuring(h, false)
    g_zPoisonSlab = 1u64

    let ti = vmemCommitAnon(256u64)
    if (ti == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    zSt8(ti + UInt64(TI64_FLAG_OFFSET), 1u64) // TYPE_FLAG_HAS_REF
    // 2 ref slots at payload +0 (obj+8) and payload +8 (obj+16)
    zSt(ti + UInt64(TI64_GCTIB_OFFSET), 0x8000_0000_0000_0003u64)

    let m = zRuntimeCurrentMutator(h)
    if (m == 0u64) { return 3i32 }

    // Create an old target object and a holder object, promote both to old.
    let oldTarget = zMccNewObject(ti, 32u32)
    let holder = zMccNewObject(ti, 32u32)
    if (oldTarget == 0u64 || holder == 0u64) { return 4i32 }
    zRootSet(m, 0u64, oldTarget)
    zRootSet(m, 1u64, holder)
    let _ = zMccInvokeGC(false)
    let _ = zMccInvokeGC(false)
    let oldAddr = zRootGet(m, 0u64)
    let holderAddr = zRootGet(m, 1u64)
    if (!zIsOldPage(zPageOf(h, oldAddr)) || !zIsOldPage(zPageOf(h, holderAddr))) { return 5i32 }

    // Craft the exact pre-RelocateStart one-epoch color on holderAddr+8 (old target)
    // and raw 0 on holderAddr+16, then simulate zRememberPromotedFields after a
    // RelocateStart flip (remap flipped once relative to stored color).
    var preFlipCfg = zColor(h)
    let singleEpochOld = preFlipCfg.storeGood(ZAddress.make(oldAddr)).raw
    if ((singleEpochOld & Z_POINTER_REMEMBERED_MASK) == Z_POINTER_REMEMBERED_MASK) { return 6i32 }
    zStRel(holderAddr + 8u64, singleEpochOld)
    zStRel(holderAddr + 16u64, 0u64)

    var postFlipCfg = preFlipCfg
    postFlipCfg.flipYoungRelocateStart()
    zRememberPromotedFields(h, holderAddr, postFlipCfg)

    let afterOld = zLdAcq(holderAddr + 8u64)
    let afterNull = zLdAcq(holderAddr + 16u64)
    // Both slots must now carry BOTH remembered bits (store-bad in every epoch).
    if ((afterOld & Z_POINTER_REMEMBERED_MASK) != Z_POINTER_REMEMBERED_MASK) { return 7i32 }
    if ((afterNull & Z_POINTER_REMEMBERED_MASK) != Z_POINTER_REMEMBERED_MASK) { return 8i32 }
    if (postFlipCfg.uncolorUnsafe(ZPointer.make(afterOld)).raw != oldAddr) { return 9i32 }
    if (postFlipCfg.uncolorUnsafe(ZPointer.make(afterNull)).raw != 0u64) { return 10i32 }

    // Advance 2 full young cycles (wrapping the 2-state mark/remap epoch) and verify
    // storing a new young object into holderAddr+8 STILL triggers remset insertion
    // and keeps the young object alive across the next minor GC!
    let _ = zMccInvokeGC(false)
    let _ = zMccInvokeGC(false)
    let curHolder = zRootGet(m, 1u64)
    let preStoreRaw = zLdAcq(curHolder + 8u64)
    if ((preStoreRaw & zLd(h + ZH_STORE_BAD)) == 0u64) { return 11i32 }

    let youngChild = zMccNewObject(ti, 32u32)
    if (youngChild == 0u64) { return 12i32 }
    zSt(youngChild + 24u64, 0x1357_2468_ABCD_EF01u64)
    zFieldStore(m, curHolder + 8u64, youngChild)
    let _ = zMccInvokeGC(false)

    let finalHolder = zRootGet(m, 1u64)
    let survived = zFieldLoad(m, finalHolder + 8u64)
    if (survived == 0u64 || zLd(survived + 24u64) != 0x1357_2468_ABCD_EF01u64) { return 13i32 }

    zRootSet(m, 0u64, 0u64)
    zRootSet(m, 1u64, 0u64)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

var g_dumpTestDone: UInt32 = 0u32
var g_dumpTestErr: UInt32 = 0u32
var g_dumpTestHeap: UInt64 = 0u64

@C
func dumpAllocChurnWorker(_: UInt64): UInt64 {
    let h = g_dumpTestHeap
    var i = 0u32
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dumpTestDone) }) == 0u32 && i < 200u32) {
        let p = zAllocPage(h, Z_PAGE_TYPE_SMALL, zGranuleSize(h), 0u8)
        if (p != 0u64) {
            zFreePage(h, p)
        }
        i += 1u32
    }
    return 0u64
}

// Regression test for heap dump descriptor race (NoStaleDescriptorRead):
// zMccDumpCJHeapData holds ZH_ALLOC_LOCK while walking zPageStartingAt so concurrent
// zAllocPage/zFreePage cannot recycle descriptors mid-walk.
@C
@OverflowWrapping
func zgcHeapDumpAllocLock(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let pipeBuf = vmemCommitAnon(4096u64)
    let readBuf = vmemCommitAnon(4096u64)
    if (pipeBuf == 0u64 || readBuf == 0u64) { return 2i32 }
    let pr = sysSyscall2(293, Int64(pipeBuf), 0)
    if (!pr.isOk()) { return 3i32 }
    let rfd = Int32(zLd32(pipeBuf))
    let wfd = Int32(zLd32(pipeBuf + 4u64))

    g_dumpTestHeap = h
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestDone) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }, 0u32)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, dumpAllocChurnWorker, 0u64) } != 0i32) {
        let _ = sysClose(wfd)
        let _ = sysClose(rfd)
        return 4i32
    }

    var iter = 0u32
    while (iter < 40u32) {
        if (!zMccDumpCJHeapData(wfd)) {
            atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }, 5u32)
            break
        }
        let rr = sysRead(rfd, zU64ToBytePtr(readBuf), 4096u64)
        if (!rr.isOk() || rr.valU64() < 64u64) {
            atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }, 6u32)
            break
        }
        let magic = zLd(readBuf)
        let nPages = zLd(readBuf + 48u64)
        if (magic != 0x3130_3030_4448_4A43u64 || rr.valU64() != 64u64 + nPages * 32u64) {
            atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }, 7u32)
            break
        }
        var p = 0u64
        while (p < nPages) {
            let rec = readBuf + 64u64 + p * 32u64
            let sz = zLd(rec + 8u64)
            let used = zLd(rec + 16u64)
            if (sz == 0u64 || used > sz) {
                atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }, 8u32)
                break
            }
            p += 1u64
        }
        iter += 1u32
    }

    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dumpTestDone) }, 1u32)
    let _ = unsafe { pthread_join(tid, 0u64) }
    let _ = sysClose(wfd)
    let _ = sysClose(rfd)
    let _ = vmemRelease(pipeBuf, 4096u64)
    let _ = vmemRelease(readBuf, 4096u64)
    return Int32(atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dumpTestErr) }))
}

// Regression test for ZGC page allocation and TLAB overflow guards:
//  - zPageSizeFor(LARGE, near-UINT64_MAX) returns 0 instead of wrapping via zAlign
//  - zMutatorAlloc rejects RawArray count * unit overflow
//  - zTlabLiveExtendedEnd guards hardEnd - top < sizeBytes underflow & step + step/2 wrap
//  - zReserveNewLocked guards cap+size overflow and joins tail free VMEM extent at VIRTUAL_TOP
@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zgcPageAllocAndTlabBounds(): Int32 {
    // LARGE wrap returns 0
    if (zPageSizeFor(Z_PAGE_TYPE_LARGE, !0u64) != 0u64) { return 1i32 }
    if (zPageSizeFor(Z_PAGE_TYPE_LARGE, !0u64 - Z_GRANULE_SIZE + 2u64) != 0u64) { return 2i32 }

    // zTlabLiveExtendedEnd underflow & step overflow
    let tlab = vmemCommitAnon(4096u64)
    if (tlab == 0u64) { return 3i32 }
    zSt(tlab + ZNT_TOP, 0x2000u64)
    zSt(tlab + ZNT_END, 0x2400u64)
    zSt(tlab + ZNT_HARD_END, 0x2800u64)
    if (zTlabLiveExtendedEnd(tlab, 0x1000u64, 0x400u64) != 0u64) {
        let _ = vmemRelease(tlab, 4096u64)
        return 4i32
    }
    // step = !0u64 must not wrap step + step / 2 to a small value
    let ext = zTlabLiveExtendedEnd(tlab, 0x200u64, !0u64)
    if (ext != 0x2800u64) {
        let _ = vmemRelease(tlab, 4096u64)
        return 5i32
    }
    let _ = vmemRelease(tlab, 4096u64)

    // zMutatorAlloc RawArray count * unit overflow returns 0
    let h = zRuntimeHeapInit(32u64 << 20u64, 64u64 << 20u64, 1u64)
    if (h == 0u64) { return 6i32 }
    let m = zRuntimeCurrentMutator(h)
    let arrTi = vmemCommitAnon(256u64)
    if (m == 0u64 || arrTi == 0u64) { return 7i32 }
    zSt8(arrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt32(arrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)
    if (zMutatorAlloc(m, arrTi, (!0u64 / 8u64) + 1u64) != 0u64) {
        let _ = vmemRelease(arrTi, 256u64)
        return 8i32
    }
    let _ = vmemRelease(arrTi, 256u64)

    // zReserveNewLocked overflow guards and tail VMEM + bump coalescing at VIRTUAL_TOP
    let u = Z_GRANULE_SIZE // 2 MiB
    let h2 = zCreateWithGranules(7u64 * u, 10u64 * u, 1u64, 21u64)
    if (h2 == 0u64) { return 9i32 }
    zLock(h2, ZH_ALLOC_LOCK)
    if (zReserveNewLocked(h2, 0u64) != Z_NO_OFFSET) { zUnlock(h2, ZH_ALLOC_LOCK); return 10i32 }
    if (zReserveNewLocked(h2, !0u64) != Z_NO_OFFSET) { zUnlock(h2, ZH_ALLOC_LOCK); return 11i32 }
    let s0 = zReserveNewLocked(h2, 6u64 * u)
    if (s0 != 0u64) { zUnlock(h2, ZH_ALLOC_LOCK); return 12i32 }
    // Free [0, 3u) and tail [4u, 6u) into VMEM; top=6u, tailAvail=4u, cap=1u.
    zSub(h2 + ZH_CAPACITY, 5u64 * u)
    zExtentInsert(h2, ZH_VMEM_LIST, ZH_VMEM_MAP, 0u64, 3u64 * u)
    zExtentInsert(h2, ZH_VMEM_LIST, ZH_VMEM_MAP, 4u64 * u, 2u64 * u)
    // Request 5u: neither VMEM (max 3u) nor bump (4u) fits alone, must join tail [4u, 6u) + [6u, 9u).
    let sJoin = zReserveNewLocked(h2, 5u64 * u)
    let newTop = zLd(h2 + ZH_VIRTUAL_TOP)
    let newCap = zLd(h2 + ZH_CAPACITY)
    zUnlock(h2, ZH_ALLOC_LOCK)
    if (sJoin != 4u64 * u || newTop != 9u64 * u || newCap != 6u64 * u) {
        return 13i32
    }
    return 0i32
}

// Regression test for ZGC preloaded stale colored null self-healing:
// zMccLoadBarrierOnOopFieldPreloaded & zMccLoadBarrierOnWeakOopFieldPreloaded
// must self-heal stale colored nulls to cfg.colorNull() before returning 0u64,
// while leaving raw 0u64 and concurrent store-good writes untouched.
@C
@OverflowWrapping
func zgcPreloadedStaleNullSelfHeal(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let ti = vmemCommitAnon(256u64)
    let slots = vmemCommitAnon(4096u64)
    if (ti == 0u64 || slots == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    let obj = zMccNewObject(ti, 32u32)
    if (obj == 0u64) { return 3i32 }

    let cfg0 = zColor(h)
    let staleNull = cfg0.colorNull().raw
    if (staleNull == 0u64 || !ZPointer.make(staleNull).isNullAny()) { return 4i32 }

    // Advance remap + mark epochs so staleNull is both load-bad and mark-bad.
    var cfg1 = cfg0
    cfg1.flipYoungRelocateStart()
    cfg1.flipYoungMarkStart()
    zSetColor(h, cfg1)
    if ((staleNull & cfg1.loadBadMask) == 0u64 || (staleNull & cfg1.markBadMask) == 0u64) { return 5i32 }

    // 1. Strong preloaded load barrier heals stale colored null to cfg1.colorNull().
    zStRel(slots, staleNull)
    if (zMccLoadBarrierOnOopFieldPreloaded(staleNull, slots) != 0u64) { return 6i32 }
    let healedStrong = zLdAcq(slots)
    if (healedStrong != cfg1.colorNull().raw || (healedStrong & cfg1.loadBadMask) != 0u64) { return 7i32 }

    // 2. Weak preloaded load barrier heals load-bad/mark-bad stale colored null to cfg1.colorNull().
    zStRel(slots + 8u64, staleNull)
    if (zMccLoadBarrierOnWeakOopFieldPreloaded(staleNull, slots + 8u64) != 0u64) { return 8i32 }
    let healedWeak = zLdAcq(slots + 8u64)
    if (healedWeak != cfg1.colorNull().raw || (healedWeak & cfg1.markBadMask) != 0u64) { return 9i32 }

    // 3. Weak preloaded load barrier heals load-good/mark-bad stale colored null to cfg2.colorNull().
    let markStaleNull = cfg1.colorNull().raw
    var cfg2 = cfg1
    cfg2.flipYoungMarkStart()
    zSetColor(h, cfg2)
    if ((markStaleNull & cfg2.loadBadMask) != 0u64 || (markStaleNull & cfg2.markBadMask) == 0u64) { return 10i32 }
    zStRel(slots + 16u64, markStaleNull)
    if (zMccLoadBarrierOnWeakOopFieldPreloaded(markStaleNull, slots + 16u64) != 0u64) { return 11i32 }
    let healedWeakMark = zLdAcq(slots + 16u64)
    if (healedWeakMark != cfg2.colorNull().raw || (healedWeakMark & cfg2.markBadMask) != 0u64) { return 12i32 }

    // 4. Raw 0u64 must remain 0u64 on both barriers.
    zStRel(slots + 24u64, 0u64)
    if (zMccLoadBarrierOnOopFieldPreloaded(0u64, slots + 24u64) != 0u64) { return 13i32 }
    if (zLdAcq(slots + 24u64) != 0u64) { return 14i32 }
    if (zMccLoadBarrierOnWeakOopFieldPreloaded(0u64, slots + 24u64) != 0u64) { return 15i32 }
    if (zLdAcq(slots + 24u64) != 0u64) { return 16i32 }

    // 5. Concurrent store-good write must NOT be clobbered by stale null heal CAS.
    let liveGood = cfg2.storeGood(ZAddress.make(obj)).raw
    zStRel(slots + 32u64, liveGood)
    if (zMccLoadBarrierOnOopFieldPreloaded(staleNull, slots + 32u64) != 0u64) { return 17i32 }
    if (zLdAcq(slots + 32u64) != liveGood) { return 18i32 }
    if (zMccLoadBarrierOnWeakOopFieldPreloaded(staleNull, slots + 32u64) != 0u64) { return 19i32 }
    if (zLdAcq(slots + 32u64) != liveGood) { return 20i32 }

    zSetColor(h, cfg0)
    let _ = vmemRelease(slots, 4096u64)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

// Regression test for ZGC weak load barrier mark-good self-healing:
// zMccLoadBarrierOnWeakOopFieldPreloaded must check markBadMask (not only loadBadMask)
// and heal via zBarrierSelfHealMarkGood so load-good/mark-bad weak slots and racing
// load-good-only upgrades both reach mark-good without clobbering concurrent stores.
@C
@OverflowWrapping
func zgcWeakLoadBarrierMarkGoodHeal(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let ti = vmemCommitAnon(256u64)
    let slots = vmemCommitAnon(4096u64)
    if (ti == 0u64 || slots == 0u64) { return 2i32 }
    zSt8(ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    let obj = zMccNewObject(ti, 32u32)
    let obj2 = zMccNewObject(ti, 32u32)
    if (obj == 0u64 || obj2 == 0u64 || obj == obj2) { return 3i32 }

    let cfg0 = zColor(h)
    let weakRaw = cfg0.storeGood(ZAddress.make(obj)).raw

    // Enter MARK phase (young mark flip only -> weakRaw is load-good AND mark-bad).
    let prevSeq = zLd(h + ZH_YOUNG_SEQ)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq + 1u64)
    var cfgMark = cfg0
    cfgMark.flipYoungMarkStart()
    zSetColor(h, cfgMark)
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_MARK)

    if ((weakRaw & cfgMark.loadBadMask) != 0u64 || (weakRaw & cfgMark.markBadMask) == 0u64) { return 4i32 }

    // 1. Load-good/mark-bad weak slot must self-heal to mark-good during MARK.
    zStRel(slots, weakRaw)
    let r1 = zMccLoadBarrierOnWeakOopFieldPreloaded(weakRaw, slots)
    if (r1 != obj) { return 5i32 }
    let healed1 = zLdAcq(slots)
    if ((healed1 & cfgMark.markBadMask) != 0u64) { return 6i32 }
    if ((healed1 & cfgMark.loadBadMask) != 0u64) { return 7i32 }
    if ((healed1 & Z_POINTER_REMEMBERED_MASK) != Z_POINTER_REMEMBERED_MASK) { return 8i32 }
    if (cfgMark.uncolor(ZPointer.make(healed1)).raw != obj) { return 9i32 }

    // 2. CAS upgrade race: another barrier healed slot to load-good (still mark-bad);
    //    weak barrier must retry CAS and upgrade load-good -> mark-good.
    var cfgRelocMark = cfgMark
    cfgRelocMark.flipYoungRelocateStart()
    zSetColor(h, cfgRelocMark)
    let loadGoodOnly = cfgRelocMark.loadGood(ZAddress.make(obj), ZPointer.make(weakRaw)).raw
    if ((loadGoodOnly & cfgRelocMark.loadBadMask) != 0u64 || (loadGoodOnly & cfgRelocMark.markBadMask) == 0u64) {
        return 10i32
    }
    zStRel(slots + 8u64, loadGoodOnly)
    let r2 = zMccLoadBarrierOnWeakOopFieldPreloaded(weakRaw, slots + 8u64)
    if (r2 != obj) { return 11i32 }
    let healed2 = zLdAcq(slots + 8u64)
    if ((healed2 & cfgRelocMark.markBadMask) != 0u64 || cfgRelocMark.uncolor(ZPointer.make(healed2)).raw != obj) {
        return 12i32
    }

    // 3. Concurrent store-good write to obj2 must NOT be clobbered by weak self-heal.
    let concurrentStore = cfgRelocMark.storeGood(ZAddress.make(obj2)).raw
    zStRel(slots + 16u64, concurrentStore)
    if (zMccLoadBarrierOnWeakOopFieldPreloaded(weakRaw, slots + 16u64) != obj) { return 13i32 }
    if (zLdAcq(slots + 16u64) != concurrentStore) { return 14i32 }

    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq)
    zSetColor(h, cfg0)
    let _ = vmemRelease(slots, 4096u64)
    let _ = vmemRelease(ti, 256u64)
    return 0i32
}

// Regression test for ZGC AArch64 complement-mode forwarding routing:
// zMakeLoadGood must use cfg.isOldLoadGood(ptr) (applying cfg.remapBits) so
// AArch64 complement mode (aarch64Complement == true) routes old-bad and
// double-bad lookups to ZH_OLD_FWD and young-bad/old-good lookups to ZH_YOUNG_FWD.
@C
@OverflowWrapping
func zgcMakeLoadGoodAarch64Routing(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let fwdMem = vmemCommitAnon(4096u64)
    if (fwdMem == 0u64) { return 2i32 }

    let bits = zLd(h + ZH_COLOR)
    let cfgA0 = ZColorState.create(bits, true)
    let srcAddr = zAddressOf(h, 0x100u64)
    let oldDst = zAddressOf(h, 0x2000u64)
    let youngDst = zAddressOf(h, 0x4000u64)

    let oldFwd = fwdMem
    let fOld = ZForwarding.fromBuffer(ZOffset.make(0u64), zGranuleSize(h), 3u64,
        zU64ToU64Ptr(oldFwd + Z_FWD_HEADER_BYTES), 8u64, Z_PAGE_AGE_OLD, Z_PAGE_AGE_OLD)
    let oldCursor = fOld.findAddress(ZAddressUnsafe.make(srcAddr), cfgA0)[1]
    if (fOld.insertAddress(ZAddress.make(srcAddr), ZAddress.make(oldDst), oldCursor, cfgA0).raw != oldDst) {
        let _ = vmemRelease(fwdMem, 4096u64)
        return 3i32
    }
    unsafe { zU64ToForwardingPtr(oldFwd).write(fOld) }

    let youngFwd = fwdMem + 512u64
    let fYoung = ZForwarding.fromBuffer(ZOffset.make(0u64), zGranuleSize(h), 3u64,
        zU64ToU64Ptr(youngFwd + Z_FWD_HEADER_BYTES), 8u64, 0u8, 1u8)
    let youngCursor = fYoung.findAddress(ZAddressUnsafe.make(srcAddr), cfgA0)[1]
    if (fYoung.insertAddress(ZAddress.make(srcAddr), ZAddress.make(youngDst), youngCursor, cfgA0).raw != youngDst) {
        let _ = vmemRelease(fwdMem, 4096u64)
        return 4i32
    }
    unsafe { zU64ToForwardingPtr(youngFwd).write(fYoung) }

    let oldTblSlot = zLd(h + ZH_OLD_FWD)
    let youngTblSlot = zLd(h + ZH_YOUNG_FWD)
    let savedOld = zLdAcq(oldTblSlot)
    let savedYoung = zLdAcq(youngTblSlot)
    zStRel(oldTblSlot, oldFwd)
    zStRel(youngTblSlot, youngFwd)

    var rc = 0i32
    // AArch64 complement mode: epoch 00 pointer has 3 remap bits set (0xE000).
    let rawA0 = cfgA0.storeGood(ZAddress.make(srcAddr)).raw

    // 1. Old relocate flip (epoch 10): old-bad -> MUST route to ZH_OLD_FWD (oldDst).
    var cfgAOld = cfgA0
    cfgAOld.flipOldRelocateStart()
    if (cfgAOld.isOldLoadGood(ZPointer.make(rawA0))) { rc = 5i32 }
    if (rc == 0i32 && zMakeLoadGood(h, rawA0, cfgAOld) != oldDst) { rc = 6i32 }

    // 2. Young relocate flip (epoch 01): old-good/young-bad -> MUST route to ZH_YOUNG_FWD (youngDst).
    var cfgAYoung = cfgA0
    cfgAYoung.flipYoungRelocateStart()
    if (rc == 0i32 && !cfgAYoung.isOldLoadGood(ZPointer.make(rawA0))) { rc = 7i32 }
    if (rc == 0i32 && zMakeLoadGood(h, rawA0, cfgAYoung) != youngDst) { rc = 8i32 }

    // 3. Both flipped (epoch 11): double-bad -> MUST route to ZH_OLD_FWD (oldDst).
    var cfgABoth = cfgAOld
    cfgABoth.flipYoungRelocateStart()
    if (rc == 0i32 && cfgABoth.isOldLoadGood(ZPointer.make(rawA0))) { rc = 9i32 }
    if (rc == 0i32 && zMakeLoadGood(h, rawA0, cfgABoth) != oldDst) { rc = 10i32 }

    // 4. x86_64 uncomplemented mode parity.
    let cfgX0 = ZColorState.create(bits, false)
    let rawX0 = cfgX0.storeGood(ZAddress.make(srcAddr)).raw
    var cfgXOld = cfgX0
    cfgXOld.flipOldRelocateStart()
    if (rc == 0i32 && zMakeLoadGood(h, rawX0, cfgXOld) != oldDst) { rc = 11i32 }
    var cfgXYoung = cfgX0
    cfgXYoung.flipYoungRelocateStart()
    if (rc == 0i32 && zMakeLoadGood(h, rawX0, cfgXYoung) != youngDst) { rc = 12i32 }

    zStRel(oldTblSlot, savedOld)
    zStRel(youngTblSlot, savedYoung)
    let _ = vmemRelease(fwdMem, 4096u64)
    return rc
}

// Regression test: zMccArrayCopyStruct must run GC barriers (coloring on
// plain->heap, healing stale colors on heap->heap and overlapping backward
// shifts, uncoloring on heap->plain) instead of taking the raw memmove fallback.
@C
@OverflowWrapping
func zgcArrayCopyStructBarriers(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let meta = vmemCommitAnon(4096u64)
    let plainBuf = vmemCommitAnon(4096u64)
    if (meta == 0u64 || plainBuf == 0u64) { return 2i32 }

    let objTi = meta
    let structTi = meta + 256u64
    let arrTi = meta + 512u64

    zSt8(objTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(objTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    // 16-byte struct: word 0 = ref, word 1 = scalar.
    zSt8(structTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_STRUCT)) & 0xFFu64)
    zSt8(structTi + UInt64(TI64_FLAG_OFFSET), UInt64(TYPE_FLAG_HAS_REF_FIELD))
    zSt32(structTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)
    zSt(structTi + UInt64(TI64_GCTIB_OFFSET), GCTIB_INLINE_SIGN_BIT | 1u64)

    zSt8(arrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(arrTi + UInt64(TI64_SUPER_OFFSET), structTi)
    zSt32(arrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)

    let refA = zMccNewObject(objTi, 32u32)
    let refB = zMccNewObject(objTi, 32u32)
    let refC = zMccNewObject(objTi, 32u32)
    let srcArr = zMccNewArray(arrTi, 4)
    let dstArr = zMccNewArray(arrTi, 4)
    if (refA == 0u64 || refB == 0u64 || refC == 0u64 || srcArr == 0u64 || dstArr == 0u64) {
        return 3i32
    }
    let srcBase = srcArr + UInt64(ARRAY_HEADER_SIZE)
    let dstBase = dstArr + UInt64(ARRAY_HEADER_SIZE)

    let cfg0 = zColor(h)
    var rc = 0i32

    // 1. Plain -> Heap: reference slots must become store-good colored pointers.
    zSt(plainBuf, refA)
    zSt(plainBuf + 8u64, 0xAAAA_0001u64)
    zSt(plainBuf + 16u64, refB)
    zSt(plainBuf + 24u64, 0xBBBB_0002u64)
    let _ = zMccArrayCopyStruct(dstArr, dstBase, 32u64, 0u64, plainBuf, 32u64)
    let goodA0 = cfg0.storeGood(ZAddress.make(refA)).raw
    let goodB0 = cfg0.storeGood(ZAddress.make(refB)).raw
    if (goodA0 == refA || goodB0 == refB) { rc = 4i32 }
    if (rc == 0i32 && (zLdAcq(dstBase) != goodA0 || zLd(dstBase + 8u64) != 0xAAAA_0001u64)) { rc = 5i32 }
    if (rc == 0i32 && (zLdAcq(dstBase + 16u64) != goodB0 || zLd(dstBase + 24u64) != 0xBBBB_0002u64)) { rc = 6i32 }

    // 2. Heap -> Heap after color flip: stale store-bad pointers must heal to cfg1.storeGood.
    let goodC0 = cfg0.storeGood(ZAddress.make(refC)).raw
    zStRel(srcBase, goodA0)
    zSt(srcBase + 8u64, 0x1111_0001u64)
    zStRel(srcBase + 16u64, goodC0)
    zSt(srcBase + 24u64, 0x2222_0002u64)

    var cfg1 = cfg0
    cfg1.flipYoungMarkStart()
    zSetColor(h, cfg1)
    let goodA1 = cfg1.storeGood(ZAddress.make(refA)).raw
    let goodC1 = cfg1.storeGood(ZAddress.make(refC)).raw
    if (rc == 0i32 && (goodA1 == goodA0 || (goodA0 & cfg1.storeBadMask) == 0u64)) { rc = 7i32 }
    if (rc == 0i32) {
        let _ = zMccArrayCopyStruct(dstArr, dstBase, 32u64, srcArr, srcBase, 32u64)
        if (zLdAcq(dstBase) != goodA1 || zLd(dstBase + 8u64) != 0x1111_0001u64) { rc = 8i32 }
        if (rc == 0i32 && (zLdAcq(dstBase + 16u64) != goodC1 || zLd(dstBase + 24u64) != 0x2222_0002u64)) { rc = 9i32 }
    }

    // 3. Overlapping backward shift inside dstArr ([0..1] -> [1..2]) after second flip.
    var cfg2 = cfg1
    cfg2.flipYoungMarkStart()
    zSetColor(h, cfg2)
    let goodA2 = cfg2.storeGood(ZAddress.make(refA)).raw
    let goodC2 = cfg2.storeGood(ZAddress.make(refC)).raw
    if (rc == 0i32) {
        let _ = zMccArrayCopyStruct(dstArr, dstBase + 16u64, 32u64, dstArr, dstBase, 32u64)
        if (zLdAcq(dstBase + 16u64) != goodA2 || zLd(dstBase + 24u64) != 0x1111_0001u64) { rc = 10i32 }
        if (rc == 0i32 && (zLdAcq(dstBase + 32u64) != goodC2 || zLd(dstBase + 40u64) != 0x2222_0002u64)) { rc = 11i32 }
    }

    // 4. Heap -> Plain: reference slots must be uncolored.
    if (rc == 0i32) {
        zSt(plainBuf, 0u64)
        zSt(plainBuf + 8u64, 0u64)
        zSt(plainBuf + 16u64, 0u64)
        zSt(plainBuf + 24u64, 0u64)
        let _ = zMccArrayCopyStruct(0u64, plainBuf, 32u64, dstArr, dstBase + 16u64, 32u64)
        if (zLd(plainBuf) != refA || zLd(plainBuf + 8u64) != 0x1111_0001u64) { rc = 12i32 }
        if (rc == 0i32 && (zLd(plainBuf + 16u64) != refC || zLd(plainBuf + 24u64) != 0x2222_0002u64)) { rc = 13i32 }
    }

    // A partial final element must not extend a right shift past its byte span.
    if (rc == 0i32) {
        zSt(dstBase + 56u64, 0xCAFEu64)
        let _ = zMccArrayCopyStruct(dstArr, dstBase + 32u64, 24u64, dstArr, dstBase + 16u64, 24u64)
        if (zLdAcq(dstBase + 32u64) != goodA2 || zLd(dstBase + 40u64) != 0x1111_0001u64) { rc = 15i32 }
        if (zLd(dstBase + 56u64) != 0xCAFEu64) { rc = 16i32 }
    }

    // 5. Fallback path when gctib == 0 must safely copy raw bytes via zRawMemMove.
    if (rc == 0i32) {
        zSt(structTi + UInt64(TI64_GCTIB_OFFSET), 0u64)
        zSt(plainBuf + 64u64, 0xCAFE_0001u64)
        zSt(plainBuf + 72u64, 0xCAFE_0002u64)
        zSt(plainBuf + 128u64, 0u64)
        zSt(plainBuf + 136u64, 0u64)
        let _ = zMccArrayCopyStruct(dstArr, plainBuf + 128u64, 16u64, 0u64, plainBuf + 64u64, 16u64)
        if (zLd(plainBuf + 128u64) != 0xCAFE_0001u64 || zLd(plainBuf + 136u64) != 0xCAFE_0002u64) { rc = 14i32 }
    }

    zSetColor(h, cfg0)
    let _ = vmemRelease(plainBuf, 4096u64)
    let _ = vmemRelease(meta, 4096u64)
    return rc
}

// Regression test: zMccArrayCopyGeneric must enforce its empty/null guard and
// dispatch scalar, reference, and ref-bearing struct arrays accurately.
@C
@OverflowWrapping
func zgcArrayCopyGenericDispatch(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let meta = vmemCommitAnon(4096u64)
    if (meta == 0u64) { return 2i32 }

    let objTi = meta
    let refArrTi = meta + 256u64
    let structTi = meta + 512u64
    let structArrTi = meta + 768u64
    let u64Ti = meta + 1024u64
    let u64ArrTi = meta + 1280u64

    zSt8(objTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(objTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    zSt8(refArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(refArrTi + UInt64(TI64_SUPER_OFFSET), objTi)
    zSt32(refArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)

    zSt8(structTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_STRUCT)) & 0xFFu64)
    zSt8(structTi + UInt64(TI64_FLAG_OFFSET), UInt64(TYPE_FLAG_HAS_REF_FIELD))
    zSt32(structTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)
    zSt(structTi + UInt64(TI64_GCTIB_OFFSET), GCTIB_INLINE_SIGN_BIT | 1u64)

    zSt8(structArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(structArrTi + UInt64(TI64_SUPER_OFFSET), structTi)
    zSt32(structArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)

    zSt8(u64Ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_UINT64)) & 0xFFu64)
    zSt32(u64Ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)

    zSt8(u64ArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(u64ArrTi + UInt64(TI64_SUPER_OFFSET), u64Ti)
    zSt32(u64ArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)

    let refA = zMccNewObject(objTi, 32u32)
    let refB = zMccNewObject(objTi, 32u32)
    let uSrc = zMccNewArray(u64ArrTi, 3)
    let uDst = zMccNewArray(u64ArrTi, 3)
    let rSrc = zMccNewObjArray(refArrTi, 2)
    let rDst = zMccNewObjArray(refArrTi, 2)
    let sSrc = zMccNewArray(structArrTi, 2)
    let sDst = zMccNewArray(structArrTi, 2)
    if (refA == 0u64 || refB == 0u64 || uSrc == 0u64 || uDst == 0u64 ||
        rSrc == 0u64 || rDst == 0u64 || sSrc == 0u64 || sDst == 0u64) {
        return 3i32
    }

    let uSrcBase = uSrc + UInt64(ARRAY_HEADER_SIZE)
    let uDstBase = uDst + UInt64(ARRAY_HEADER_SIZE)
    let rSrcBase = rSrc + UInt64(ARRAY_HEADER_SIZE)
    let rDstBase = rDst + UInt64(ARRAY_HEADER_SIZE)
    let sSrcBase = sSrc + UInt64(ARRAY_HEADER_SIZE)
    let sDstBase = sDst + UInt64(ARRAY_HEADER_SIZE)

    let cfg0 = zColor(h)
    var rc = 0i32

    // 1. Empty/null guards must be no-ops and leave destination untouched.
    zSt(uSrcBase, 0x1111_2222_3333_4444u64)
    zSt(uDstBase, 0xDEAD_BEEF_CAFE_0001u64)
    let _ = zMccArrayCopyGeneric(uDst, uDstBase, 0u64, uSrc, uSrcBase, 8u64)
    let _ = zMccArrayCopyGeneric(uDst, uDstBase, 8u64, uSrc, uSrcBase, 0u64)
    let _ = zMccArrayCopyGeneric(uDst, uDstBase, 8u64, 0u64, uSrcBase, 8u64)
    if (zLd(uDstBase) != 0xDEAD_BEEF_CAFE_0001u64) { rc = 4i32 }

    // 2. Scalar array copy must actually copy min(srcSize, dstSize) bytes.
    zSt(uSrcBase, 0x101u64)
    zSt(uSrcBase + 8u64, 0x202u64)
    zSt(uSrcBase + 16u64, 0x303u64)
    zSt(uDstBase, 0x901u64)
    zSt(uDstBase + 8u64, 0x902u64)
    zSt(uDstBase + 16u64, 0x903u64)
    if (rc == 0i32) {
        let _ = zMccArrayCopyGeneric(uDst, uDstBase, 16u64, uSrc, uSrcBase, 24u64)
        if (zLd(uDstBase) != 0x101u64 || zLd(uDstBase + 8u64) != 0x202u64 || zLd(uDstBase + 16u64) != 0x903u64) {
            rc = 5i32
        }
    }

    // 3. Reference array dispatch -> zMccArrayCopyRef (heals stale colors).
    let goodA0 = cfg0.storeGood(ZAddress.make(refA)).raw
    let goodB0 = cfg0.storeGood(ZAddress.make(refB)).raw
    zStRel(rSrcBase, goodA0)
    zStRel(rSrcBase + 8u64, goodB0)

    var cfg1 = cfg0
    cfg1.flipYoungMarkStart()
    zSetColor(h, cfg1)
    let goodA1 = cfg1.storeGood(ZAddress.make(refA)).raw
    let goodB1 = cfg1.storeGood(ZAddress.make(refB)).raw
    if (rc == 0i32) {
        let _ = zMccArrayCopyGeneric(rDst, rDstBase, 16u64, rSrc, rSrcBase, 16u64)
        if (zLdAcq(rDstBase) != goodA1 || zLdAcq(rDstBase + 8u64) != goodB1) { rc = 6i32 }
    }

    // 4. Ref-bearing struct array dispatch -> zMccArrayCopyStruct (heals stale colors).
    zStRel(sSrcBase, goodB0)
    zSt(sSrcBase + 8u64, 0x7777u64)
    zStRel(sSrcBase + 16u64, goodA0)
    zSt(sSrcBase + 24u64, 0x8888u64)
    if (rc == 0i32) {
        let _ = zMccArrayCopyGeneric(sDst, sDstBase, 32u64, sSrc, sSrcBase, 32u64)
        if (zLdAcq(sDstBase) != goodB1 || zLd(sDstBase + 8u64) != 0x7777u64) { rc = 7i32 }
        if (rc == 0i32 && (zLdAcq(sDstBase + 16u64) != goodA1 || zLd(sDstBase + 24u64) != 0x8888u64)) { rc = 8i32 }
    }

    zSetColor(h, cfg0)
    let _ = vmemRelease(meta, 4096u64)
    return rc
}

// Regression test: zCopySmallFast must use overlap-safe memmove whenever dst
// and src overlap (in particular right-shift where dst - src < len while
// wrapping src - dst >= len), and copy all disjoint fast-path sizes accurately.
@C
@OverflowWrapping
func zgcCopySmallFastOverlap(): Int32 {
    let buf = vmemCommitAnon(4096u64)
    if (buf == 0u64) { return 1i32 }

    // 1. Overlapping aligned right-shift for 24, 32, and 64 bytes:
    //    dst - src = 8 < len, src - dst = (0 - 8) mod 2^64 >= len.
    //    If && were mutated to ||, rawMemCopy's forward unroll overwrites every
    //    subsequent word with word 0.
    var lens = VArray<UInt64, $3>(repeat: 0u64)
    lens[0] = 24u64
    lens[1] = 32u64
    lens[2] = 64u64
    var li: Int64 = 0
    while (li < 3) {
        let len = lens[li]
        let words = len >> 3u64
        var w = 0u64
        while (w < words + 2u64) {
            zSt(buf + (w << 3u64), 0xA000_0000_0000_0000u64 | (UInt64(li) << 16u64) | (w + 1u64))
            w += 1u64
        }
        zCopySmallFast(buf + 8u64, buf, len)
        if (zLd(buf) != (0xA000_0000_0000_0000u64 | (UInt64(li) << 16u64) | 1u64)) {
            let _ = vmemRelease(buf, 4096u64)
            return Int32(2 + li * 2)
        }
        w = 0u64
        while (w < words) {
            let expected = 0xA000_0000_0000_0000u64 | (UInt64(li) << 16u64) | (w + 1u64)
            if (zLd(buf + ((w + 1u64) << 3u64)) != expected) {
                let _ = vmemRelease(buf, 4096u64)
                return Int32(3 + li * 2)
            }
            w += 1u64
        }
        li += 1
    }

    // 2. Overlapping aligned left-shift for 32 bytes.
    var w = 0u64
    while (w < 6u64) {
        zSt(buf + (w << 3u64), 0xB000_0000_0000_0000u64 | (w + 1u64))
        w += 1u64
    }
    zCopySmallFast(buf, buf + 8u64, 32u64)
    w = 0u64
    while (w < 4u64) {
        if (zLd(buf + (w << 3u64)) != (0xB000_0000_0000_0000u64 | (w + 2u64))) {
            let _ = vmemRelease(buf, 4096u64)
            return 10i32
        }
        w += 1u64
    }

    // 3. Overlapping unaligned right-shift (dst = buf + 3, src = buf, len = 24).
    var i = 0u64
    while (i < 40u64) {
        zSt8(buf + i, (i + 1u64) & 0xFFu64)
        i += 1u64
    }
    zCopySmallFast(buf + 3u64, buf, 24u64)
    i = 0u64
    while (i < 24u64) {
        if (zLd8(buf + 3u64 + i) != ((i + 1u64) & 0xFFu64)) {
            let _ = vmemRelease(buf, 4096u64)
            return 11i32
        }
        i += 1u64
    }

    // 4. Overlapping 16-byte aligned right-shift (load-both-before-store fast path).
    zSt(buf, 0xC001u64)
    zSt(buf + 8u64, 0xC002u64)
    zSt(buf + 16u64, 0xC003u64)
    zCopySmallFast(buf + 8u64, buf, 16u64)
    if (zLd(buf + 8u64) != 0xC001u64 || zLd(buf + 16u64) != 0xC002u64) {
        let _ = vmemRelease(buf, 4096u64)
        return 12i32
    }

    // 5. Disjoint fast paths: 1, 4, 8, 16, 24, 72 bytes.
    let dst = buf + 512u64
    var dLens = VArray<UInt64, $6>(repeat: 0u64)
    dLens[0] = 1u64
    dLens[1] = 4u64
    dLens[2] = 8u64
    dLens[3] = 16u64
    dLens[4] = 24u64
    dLens[5] = 72u64
    var di: Int64 = 0
    while (di < 6) {
        let dl = dLens[di]
        i = 0u64
        while (i < dl + 8u64) {
            zSt8(buf + i, ((i + UInt64(di) * 13u64 + 7u64) & 0xFFu64))
            zSt8(dst + i, 0xEEu64)
            i += 1u64
        }
        zCopySmallFast(dst, buf, dl)
        i = 0u64
        while (i < dl) {
            if (zLd8(dst + i) != ((i + UInt64(di) * 13u64 + 7u64) & 0xFFu64)) {
                let _ = vmemRelease(buf, 4096u64)
                return Int32(13 + di)
            }
            i += 1u64
        }
        if (zLd8(dst + dl) != 0xEEu64) {
            let _ = vmemRelease(buf, 4096u64)
            return Int32(20 + di)
        }
        di += 1
    }

    let _ = vmemRelease(buf, 4096u64)
    return 0i32
}

// Regression test: zUpdateDynamicTenuring must not overflow on
// shift comparisons when currSum >= 2^62 and must sample age-15 bucket (a <= 15).
@C
@OverflowWrapping
func zgcDynamicTenuringNoOverflow(): Int32 {
    let h = zRuntimeHeapInit(256u64 << 20u64, 512u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }
    zSetDynamicTenuring(h, true)
    let savedStress = g_zGcStress
    g_zGcStress = 0u64

    // 1. Shift-overflow witness: prevSum = 1, currSum = 0x4000_0000_0000_0000.
    // maxCap = 256 MiB, totalYoungLive = 16 MiB => logRes = 4.
    // With currSum >> prevSum, tenuring must drop to logRes - 2 = 2 (NOT jump to 7).
    var liveByAge = VArray<UInt64, $16>(repeat: 0u64)
    liveByAge[0] = 1u64
    liveByAge[1] = 0x4000_0000_0000_0000u64
    zSt(h + ZH_TENURING, 5u64)
    zUpdateDynamicTenuring(h, liveByAge, 16u64 << 20u64, 10u64)
    let chosen1 = zLd(h + ZH_TENURING)
    if (chosen1 != 2u64) {
        g_zGcStress = savedStress
        return 2i32
    }

    // 2. Age-15 bucket sampling: only ages 14 and 15 populated with 8:1 decay.
    // With a <= 15, prevSum = 8192 >= 4 * 1024 => raw = logRes + 3 = 7 (not 4).
    var liveAge15 = VArray<UInt64, $16>(repeat: 0u64)
    liveAge15[14] = 8192u64
    liveAge15[15] = 1024u64
    zSt(h + ZH_TENURING, 5u64)
    zUpdateDynamicTenuring(h, liveAge15, 16u64 << 20u64, 15u64)
    let chosen2 = zLd(h + ZH_TENURING)
    g_zGcStress = savedStress
    if (chosen2 != 7u64) {
        return 3i32
    }
    return 0i32
}

// Regression test: a local generic write of 4 GiB + 16 bytes must copy
// all of it, not size mod 2^32. The destination maps one 64 MiB memfd repeatedly and
// the source stays unwritten, so the copy needs little physical memory.
@C
@OverflowWrapping
func zgcLocalWriteGenericFullSize(): Int32 {
    if (zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64) == 0u64) { return 1i32 }
    let meta = vmemCommitAnon(4096u64)
    let s = zLocalState()
    if (meta == 0u64 || s == 0u64) { return 2i32 }
    let big = 0x1_0000_0000u64
    let window = 64u64 << 20u64
    let flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS
    let srcMap = sysMmap(0u64, big + 8192u64, VMEM_PROT_RW, flags, -1i32, 0u64)
    let dstMap = sysMmap(0u64, big + 8192u64, VMEM_PROT_RW, flags, -1i32, 0u64)
    if (srcMap.isErr() || dstMap.isErr()) { return 3i32 }
    let src = srcMap.valU64()
    let dst = dstMap.valU64()
    // Let the sparse source use huge zero pages and prefault the shared
    // destination so the copy need not fault twice per 4 KiB.
    let _ = sysMadvise(src, big, VMEM_MADV_HUGEPAGE)
    let shared = VMEM_MAP_SHARED | VMEM_MAP_FIXED | VMEM_MAP_POPULATE
    zSt(meta + 1024u64, 0x7a6763u64) // "zgc"
    let fd = sysMemfdCreate(zU64ToBytePtr(meta + 1024u64), 0u32)
    // ftruncate = 77
    if (fd.isErr() || sysSyscall2(77i64, Int64(fd.valI32()), Int64(window)).isErr()) { return 4i32 }
    var off = 0u64
    while (off < big) {
        if (sysMmap(dst + off, window, VMEM_PROT_RW, shared, fd.valI32(), 0u64).isErr()) { return 5i32 }
        off += window
    }

    // A struct type whose first word is a reference keeps the copy off the plain-data path.
    zSt8(meta + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_STRUCT)) & 0xFFu64)
    zSt8(meta + UInt64(TI64_FLAG_OFFSET), UInt64(TYPE_FLAG_HAS_REF_FIELD))
    zSt32(meta + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)
    zSt(meta + UInt64(TI64_GCTIB_OFFSET), GCTIB_INLINE_SIGN_BIT | 1u64)
    zSt(src, meta)
    let payload = src + UInt64(OBJECT_HEADER_SIZE)
    zSt(payload + big + 8u64, 0x5A5A_1234_5678_A5A5u64)

    // Register the source as a local region of this thread.
    let chunk = meta + 2048u64
    zSt(chunk + ZLC_BASE, src)
    zSt(chunk + ZLC_END, src + big + 8192u64)
    let td = s + ZLS_THREAD_TABLE
    zSt(td + ZLT_HEAD_CHUNK, chunk)
    zSt(td + ZLT_TID, 1u64)
    zSt(s + ZLS_BUDGET_USED, 4096u64)
    if (!zIsLocalAddress(src)) { return 6i32 }

    let _ = zMccWriteGeneric(0u64, dst, src, big + 16u64)
    if (zLd(dst + big + 8u64) != 0x5A5A_1234_5678_A5A5u64) { return 7i32 }
    if (zLd(dst + big + 16u64) != 0u64) { return 8i32 }
    return 0i32
}

// Verifies batched 4x + tail zMccArrayCopyRef (young & old remset, raw-zero /
// colorNull normalization, mid-batch stale color healing, forward & backward
// overlap) and 24-byte mid-ref struct zMccArrayCopyStruct (forward, backward,
// stale healing, and truncated trailing bytes).
@C
@OverflowWrapping
func zgcArrayCopyBatchAndRemset(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let meta = vmemCommitAnon(4096u64)
    if (meta == 0u64) { return 2i32 }

    let objTi = meta
    let refArrTi = meta + 256u64
    let struct24Ti = meta + 512u64
    let struct24ArrTi = meta + 768u64

    zSt8(objTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(objTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    zSt8(refArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(refArrTi + UInt64(TI64_SUPER_OFFSET), objTi)
    zSt32(refArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)

    // 24-byte struct: word 0 = scalar, word 1 = ref (bit 1), word 2 = scalar.
    zSt8(struct24Ti + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_STRUCT)) & 0xFFu64)
    zSt8(struct24Ti + UInt64(TI64_FLAG_OFFSET), UInt64(TYPE_FLAG_HAS_REF_FIELD))
    zSt32(struct24Ti + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)
    zSt(struct24Ti + UInt64(TI64_GCTIB_OFFSET), GCTIB_INLINE_SIGN_BIT | 2u64)

    zSt8(struct24ArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(struct24ArrTi + UInt64(TI64_SUPER_OFFSET), struct24Ti)
    zSt32(struct24ArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    let refA = zMccNewObject(objTi, 32u32)
    let refB = zMccNewObject(objTi, 32u32)
    let refC = zMccNewObject(objTi, 32u32)
    let refSrc = zMccNewObjArray(refArrTi, 10)
    let refDst = zMccNewObjArray(refArrTi, 10)
    let sSrc = zMccNewArray(struct24ArrTi, 8)
    let sDst = zMccNewArray(struct24ArrTi, 8)
    if (refA == 0u64 || refB == 0u64 || refC == 0u64 ||
        refSrc == 0u64 || refDst == 0u64 || sSrc == 0u64 || sDst == 0u64) {
        let _ = vmemRelease(meta, 4096u64)
        return 3i32
    }

    let cfg0 = zColor(h)
    let goodA0 = cfg0.storeGood(ZAddress.make(refA)).raw
    let goodB0 = cfg0.storeGood(ZAddress.make(refB)).raw
    let goodC0 = cfg0.storeGood(ZAddress.make(refC)).raw
    let null0 = cfg0.colorNull().raw
    let rSrcBase = refSrc + UInt64(ARRAY_HEADER_SIZE)
    let rDstBase = refDst + UInt64(ARRAY_HEADER_SIZE)

    var rc = 0i32

    // 1. 10-element ref copy (2 x 4-element batches + 2 tail) with raw zero & colorNull.
    var i = 0u64
    while (i < 10u64) {
        let v = if (i == 2u64) { 0u64 } else if (i == 5u64) { null0 } else if ((i & 1u64) == 0u64) { goodA0 } else { goodB0 }
        zStRel(rSrcBase + i * 8u64, v)
        zStRel(rDstBase + i * 8u64, 0u64)
        i += 1u64
    }
    let _ = zMccArrayCopyRef(refDst, rDstBase, 80u64, refSrc, rSrcBase, 80u64)
    i = 0u64
    while (i < 10u64 && rc == 0i32) {
        let want = if (i == 2u64 || i == 5u64) { null0 } else if ((i & 1u64) == 0u64) { goodA0 } else { goodB0 }
        if (zLdAcq(rDstBase + i * 8u64) != want) { rc = 10i32 + Int32(i) }
        i += 1u64
    }

    // 2. Flip colors: stale elements in middle of batch must heal to cfg1.storeGood.
    var cfg1 = cfg0
    cfg1.flipYoungMarkStart()
    zSetColor(h, cfg1)
    let goodA1 = cfg1.storeGood(ZAddress.make(refA)).raw
    let goodB1 = cfg1.storeGood(ZAddress.make(refB)).raw
    let goodC1 = cfg1.storeGood(ZAddress.make(refC)).raw
    let null1 = cfg1.colorNull().raw
    zStRel(rSrcBase + 3u64 * 8u64, goodC0) // stale inside first 4x batch
    zStRel(rSrcBase + 9u64 * 8u64, goodC0) // stale in tail
    if (rc == 0i32) {
        let _ = zMccArrayCopyRef(refDst, rDstBase, 80u64, refSrc, rSrcBase, 80u64)
        if (zLdAcq(rDstBase + 0u64) != goodA1 || zLdAcq(rDstBase + 16u64) != null1 ||
            zLdAcq(rDstBase + 24u64) != goodC1 || zLdAcq(rDstBase + 40u64) != null1 ||
            zLdAcq(rDstBase + 72u64) != goodC1) {
            rc = 25i32
        }
    }

    // 3. Overlapping backward shift ([0..8) -> [2..10)) and forward shift ([2..10) -> [0..8)).
    if (rc == 0i32) {
        var j = 0u64
        while (j < 10u64) {
            let v = if ((j % 3u64) == 0u64) { goodA1 } else if ((j % 3u64) == 1u64) { goodB1 } else { goodC1 }
            zStRel(rDstBase + j * 8u64, v)
            j += 1u64
        }
        // Backward overlap: dst[2..10) <- dst[0..8)
        let _ = zMccArrayCopyRef(refDst, rDstBase + 16u64, 64u64, refDst, rDstBase, 64u64)
        j = 0u64
        while (j < 8u64 && rc == 0i32) {
            let want = if ((j % 3u64) == 0u64) { goodA1 } else if ((j % 3u64) == 1u64) { goodB1 } else { goodC1 }
            if (zLdAcq(rDstBase + (j + 2u64) * 8u64) != want) { rc = 30i32 + Int32(j) }
            j += 1u64
        }
        // Forward overlap: dst[0..8) <- dst[2..10)
        if (rc == 0i32) {
            let _ = zMccArrayCopyRef(refDst, rDstBase, 64u64, refDst, rDstBase + 16u64, 64u64)
            j = 0u64
            while (j < 8u64 && rc == 0i32) {
                let want = if ((j % 3u64) == 0u64) { goodA1 } else if ((j % 3u64) == 1u64) { goodB1 } else { goodC1 }
                if (zLdAcq(rDstBase + j * 8u64) != want) { rc = 40i32 + Int32(j) }
                j += 1u64
            }
        }
    }

    // 4. Old-page destination:
    //    (a) Slots holding raw zero (0u64) or previous-epoch store-bad pointers (goodB0)
    //        must NOT take the fast skip path — they must trip the store barrier and
    //        record remembered-set bits upon mutator buffer flush.
    //    (b) Slots already holding current-epoch storeGood pointers (goodB1) take the
    //        fast 4x store-good path without tripping the barrier.
    if (rc == 0i32) {
        let dstPage = zPageOf(h, refDst)
        if (dstPage == 0u64) { rc = 50i32 }
        else {
            let savedGen = zLd8(dstPage + ZP_GEN)
            let savedAge = zLd8(dstPage + ZP_AGE)
            zSt8(dstPage + ZP_GEN, 1u64)
            zSt8(dstPage + ZP_AGE, UInt64(Z_PAGE_AGE_OLD))
            let rem = zRemsetCurrentMap(h)
            let m = zRuntimeCurrentMutator(h)
            if (m != 0u64) { zMutatorFlush(m) }
            var k = 0u64
            while (k < 8u64) {
                zStRel(rSrcBase + k * 8u64, goodA1)
                // First 4 slots: raw zero (must remember on old page!); next 4: stale goodB0.
                zStRel(rDstBase + k * 8u64, if (k < 4u64) { 0u64 } else { goodB0 })
                zBitClear(rem, zOffsetOf(h, rDstBase + k * 8u64))
                k += 1u64
            }
            let _ = zMccArrayCopyRef(refDst, rDstBase, 64u64, refSrc, rSrcBase, 64u64)
            if (m != 0u64) { zMutatorFlush(m) }
            k = 0u64
            while (k < 8u64 && rc == 0i32) {
                if (zLdAcq(rDstBase + k * 8u64) != goodA1) { rc = 51i32 }
                else if (!zBitTest(rem, zOffsetOf(h, rDstBase + k * 8u64))) { rc = 52i32 + Int32(k) }
                k += 1u64
            }
            // (b) Fast 4x old-page copy when both src and dst hold current storeGood pointers.
            if (rc == 0i32) {
                k = 0u64
                while (k < 8u64) {
                    zStRel(rSrcBase + k * 8u64, goodB1)
                    zStRel(rDstBase + k * 8u64, goodA1)
                    k += 1u64
                }
                let _ = zMccArrayCopyRef(refDst, rDstBase, 64u64, refSrc, rSrcBase, 64u64)
                k = 0u64
                while (k < 8u64 && rc == 0i32) {
                    if (zLdAcq(rDstBase + k * 8u64) != goodB1) { rc = 61i32 + Int32(k) }
                    k += 1u64
                }
            }
            // Restore page metadata & clear synthetic remset bits.
            k = 0u64
            while (k < 8u64) {
                zBitClear(rem, zOffsetOf(h, rDstBase + k * 8u64))
                k += 1u64
            }
            zSt8(dstPage + ZP_GEN, savedGen)
            zSt8(dstPage + ZP_AGE, savedAge)
        }
    }

    // 5. Specialized 24-byte mid-ref struct array (7 elements = 3x2 + 1 tail + truncated 8B guard).
    if (rc == 0i32) {
        let sSrcBase = sSrc + UInt64(ARRAY_HEADER_SIZE)
        let sDstBase = sDst + UInt64(ARRAY_HEADER_SIZE)
        var s = 0u64
        while (s < 8u64) {
            let off = s * 24u64
            zSt(sSrcBase + off, 0x1000u64 + s)
            zStRel(sSrcBase + off + 8u64, if (s == 3u64) { goodC0 } else if ((s & 1u64) == 0u64) { goodA1 } else { goodB1 })
            zSt(sSrcBase + off + 16u64, 0x2000u64 + s)
            zSt(sDstBase + off, 0xDEADu64)
            zStRel(sDstBase + off + 8u64, 0u64)
            zSt(sDstBase + off + 16u64, 0xBEEFu64)
            s += 1u64
        }
        // Copy 7 full structs + 8 truncated bytes (176 bytes): 8th struct must remain untouched.
        let _ = zMccArrayCopyStruct(sDst, sDstBase, 176u64, sSrc, sSrcBase, 176u64)
        s = 0u64
        while (s < 7u64 && rc == 0i32) {
            let off = s * 24u64
            let wantRef = if (s == 3u64) { goodC1 } else if ((s & 1u64) == 0u64) { goodA1 } else { goodB1 }
            if (zLd(sDstBase + off) != 0x1000u64 + s ||
                zLdAcq(sDstBase + off + 8u64) != wantRef ||
                zLd(sDstBase + off + 16u64) != 0x2000u64 + s) {
                rc = 70i32 + Int32(s)
            }
            s += 1u64
        }
        if (rc == 0i32 && (zLd(sDstBase + 7u64 * 24u64) != 0xDEADu64 ||
            zLd(sDstBase + 7u64 * 24u64 + 16u64) != 0xBEEFu64)) {
            rc = 79i32
        }
        // Overlapping backward shift on 24B structs ([0..5) -> [2..7)) with truncated tail (+8B).
        if (rc == 0i32) {
            let _ = zMccArrayCopyStruct(sDst, sDstBase + 48u64, 128u64, sDst, sDstBase, 128u64)
            s = 0u64
            while (s < 5u64 && rc == 0i32) {
                let dstOff = (s + 2u64) * 24u64
                let wantRef = if (s == 3u64) { goodC1 } else if ((s & 1u64) == 0u64) { goodA1 } else { goodB1 }
                if (zLd(sDstBase + dstOff) != 0x1000u64 + s ||
                    zLdAcq(sDstBase + dstOff + 8u64) != wantRef ||
                    zLd(sDstBase + dstOff + 16u64) != 0x2000u64 + s) {
                    rc = 80i32 + Int32(s)
                }
                s += 1u64
            }
        }
    }

    zSetColor(h, cfg0)
    let _ = vmemRelease(meta, 4096u64)
    return rc
}

// Verifies mark-stack empty first-capacity chunk retention in ZMarkThreadLocalStacks
// and O(1) occupancy tracking in zMarkPrefetchRingSwap / zMarkPrefetchRingTake.
@C
@OverflowWrapping
func zgcMarkStackReuseAndRingCount(): Int32 {
    let stripes = zMarkStripeSetCreate(4u64)
    let tls = zMarkTlsCreate(4u64)
    if (stripes.isNull() || tls.isNull()) { return 1i32 }

    let slots = CPointer<UInt64>(CPointer<UInt8>(tls))
    let e1 = ZMarkStackEntry.forObject(0x100u64, true, true, true, false)
    let e2 = ZMarkStackEntry.forObject(0x200u64, true, true, true, false)

    // 1. Push 1 entry, pop it: TLS must report empty, flush must return false,
    //    and the first-capacity chunk pointer must be retained and reused on next push.
    if (!zMarkTlsPush(tls, stripes, 1u64, e1, false)) { return 2i32 }
    let firstPtr = unsafe { slots.read(1) }
    if (firstPtr == 0u64 || zMarkTlsIsEmpty(tls)) { return 3i32 }
    let p1 = zMarkTlsPop(tls, stripes, 1u64)
    if (!p1[0] || p1[1].objectAddress() != 0x100u64) { return 4i32 }
    if (!zMarkTlsIsEmpty(tls)) { return 5i32 }
    if (zMarkTlsFlush(tls, stripes)) { return 6i32 }
    if (unsafe { slots.read(1) } != firstPtr) { return 7i32 }
    if (!zMarkTlsPush(tls, stripes, 1u64, e2, false)) { return 8i32 }
    if (unsafe { slots.read(1) } != firstPtr || zMarkTlsIsEmpty(tls)) { return 9i32 }
    let p2 = zMarkTlsPop(tls, stripes, 1u64)
    if (!p2[0] || p2[1].objectAddress() != 0x200u64 || !zMarkTlsIsEmpty(tls)) { return 10i32 }

    // 2. Overflow to a regular-capacity chunk; emptying it must release it (slots[2] == 0).
    var i = 0u64
    while (i <= Z_MARK_STACK_FIRST_CAPACITY) {
        let e = ZMarkStackEntry.forObject((i + 1u64) * 8u64, true, true, true, false)
        if (!zMarkTlsPush(tls, stripes, 2u64, e, false)) { return 11i32 }
        i += 1u64
    }
    let regPop = zMarkTlsPop(tls, stripes, 2u64)
    if (!regPop[0] || regPop[1].objectAddress() != (Z_MARK_STACK_FIRST_CAPACITY + 1u64) * 8u64) { return 12i32 }
    if (unsafe { slots.read(2) } != 0u64) { return 13i32 }

    zMarkTlsDestroy(tls)
    zMarkStripeSetDestroy(stripes)

    // 3. Prefetch ring O(1) occupancy count across empty, fill-16, overflow-17, partial drain, and refill.
    var ringBuf = VArray<UInt64, $34>(repeat: 0u64)
    let ring = unsafe { CPointer<UInt64>(inout ringBuf) }
    if (zMarkPrefetchRingTake(ring) != 0u64) { return 20i32 }
    var r = 1u64
    while (r <= 16u64) {
        if (zMarkPrefetchRingSwap(ring, r * 16u64, r, 0u64) != 0u64) { return 21i32 }
        r += 1u64
    }
    if (zMarkPrefetchRingSwap(ring, 17u64 * 16u64, 17u64, 0u64) != 16u64) { return 22i32 }
    r = 2u64
    while (r <= 17u64) {
        if (zMarkPrefetchRingTake(ring) != r * 16u64) { return 23i32 }
        r += 1u64
    }
    if (zMarkPrefetchRingTake(ring) != 0u64) { return 24i32 }
    if ((unsafe { ring.read(0) } >> 8u64) != 0u64) { return 25i32 }
    if (zMarkPrefetchRingSwap(ring, 0x900u64, 9u64, 0u64) != 0u64) { return 26i32 }
    if (zMarkPrefetchRingTake(ring) != 0x900u64) { return 27i32 }
    if (zMarkPrefetchRingTake(ring) != 0u64) { return 28i32 }
    return 0i32
}

// Regression test:
//  1. Unaligned zMccArrayCopyRef crossing a granule boundary must fall back
//     cleanly instead of looping forever on toBoundary == 0.
//  2. Fallback backward zMccArrayCopyStruct with truncated srcSize (both
//     srcSize < stride and non-multiple srcSize = 2*stride + 8) must never
//     read or overwrite past srcSize.
@C
@OverflowWrapping
func zgcArrayCopyUnalignedAndFallbackBounds(): Int32 {
    let h = zRuntimeHeapInit(32u64 << 20u64, 128u64 << 20u64, 2u64)
    if (h == 0u64) { return 1i32 }

    let meta = vmemCommitAnon(4096u64)
    let plainBuf = vmemCommitAnon(4096u64)
    if (meta == 0u64 || plainBuf == 0u64) { return 2i32 }

    let objTi = meta
    let refArrTi = meta + 256u64
    let structTi = meta + 512u64
    let structArrTi = meta + 768u64

    zSt8(objTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_CLASS)) & 0xFFu64)
    zSt32(objTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 24u64)

    zSt8(refArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(refArrTi + UInt64(TI64_SUPER_OFFSET), objTi)
    zSt32(refArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 8u64)

    // 16-byte struct: word 0 = ref, word 1 = scalar.
    zSt8(structTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_STRUCT)) & 0xFFu64)
    zSt8(structTi + UInt64(TI64_FLAG_OFFSET), UInt64(TYPE_FLAG_HAS_REF_FIELD))
    zSt32(structTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)
    zSt(structTi + UInt64(TI64_GCTIB_OFFSET), GCTIB_INLINE_SIGN_BIT | 1u64)

    zSt8(structArrTi + UInt64(TI64_TYPE_OFFSET), UInt64(Int64(TYPE_KIND_RAWARRAY)) & 0xFFu64)
    zSt(structArrTi + UInt64(TI64_SUPER_OFFSET), structTi)
    zSt32(structArrTi + UInt64(TI64_INSTANCE_SIZE_OFFSET), 16u64)

    let refA = zMccNewObject(objTi, 32u32)
    let refB = zMccNewObject(objTi, 32u32)
    let structArr = zMccNewArray(structArrTi, 4)
    // Large ref array (> 1 granule = 2 MiB) guaranteed to span a granule boundary.
    let granuleBytes = 1u64 << (zGranuleShift(h) & 63u64)
    let nElems = Int64((granuleBytes >> 3u64) + 128u64)
    let bigArr = zMccNewObjArray(refArrTi, nElems)
    if (refA == 0u64 || refB == 0u64 || structArr == 0u64 || bigArr == 0u64) {
        let _ = vmemRelease(plainBuf, 4096u64)
        let _ = vmemRelease(meta, 4096u64)
        return 3i32
    }

    let cfg = zColor(h)
    let goodA = cfg.storeGood(ZAddress.make(refA)).raw
    let goodB = cfg.storeGood(ZAddress.make(refB)).raw
    var rc = 0i32

    // 1. Unaligned zMccArrayCopyRef straddling a granule boundary (forward & backward).
    let arrBase = bigArr + UInt64(ARRAY_HEADER_SIZE)
    let base = zLd(h + ZH_HEAP_BASE)
    let firstBoundary = base + zAlign((arrBase + 128u64) - base, granuleBytes)
    let dstUnaligned = firstBoundary - 4u64
    let srcUnaligned = firstBoundary - 68u64
    zStRel(srcUnaligned, goodA)
    zStRel(srcUnaligned + 8u64, goodB)
    zStRel(dstUnaligned, 0u64)
    zStRel(dstUnaligned + 8u64, 0u64)
    let _ = zMccArrayCopyRef(bigArr, dstUnaligned, 16u64, bigArr, srcUnaligned, 16u64)
    if (zLdAcq(dstUnaligned) != goodA || zLdAcq(dstUnaligned + 8u64) != goodB) {
        rc = 10i32
    }
    if (rc == 0i32) {
        // Overlapping backward unaligned copy crossing the granule boundary.
        let srcBwd = firstBoundary - 12u64
        zStRel(srcBwd, goodB)
        zStRel(srcBwd + 8u64, goodA)
        let _ = zMccArrayCopyRef(bigArr, dstUnaligned, 16u64, bigArr, srcBwd, 16u64)
        if (zLdAcq(dstUnaligned) != goodB || zLdAcq(dstUnaligned + 8u64) != goodA) {
            rc = 11i32
        }
    }

    // 2. Fallback backward zMccArrayCopyStruct (plain->plain) with truncated srcSize.
    if (rc == 0i32) {
        let sentinel0: UInt64 = 0xCAFE_BABE_1234_5678u64
        let sentinel1: UInt64 = 0xFEED_FACE_8765_4321u64
        zSt(plainBuf + 0u64, refA)
        zSt(plainBuf + 8u64, 0x1111u64)
        zSt(plainBuf + 16u64, refB)
        zSt(plainBuf + 24u64, 0x2222u64)
        zSt(plainBuf + 32u64, refA)
        zSt(plainBuf + 40u64, 0x3333u64)
        zSt(plainBuf + 48u64, sentinel0)
        zSt(plainBuf + 56u64, sentinel1)

        // srcSize = 40 (2 * 16 + 8): must copy elements 1 and 0 only, never clobbering +48/+56.
        let _ = zMccArrayCopyStruct(structArr, plainBuf + 16u64, 40u64, structArr, plainBuf, 40u64)
        if (zLd(plainBuf + 48u64) != sentinel0 || zLd(plainBuf + 56u64) != sentinel1) {
            rc = 21i32
        } else if (zLd(plainBuf + 16u64) != refA || zLd(plainBuf + 24u64) != 0x1111u64 ||
            zLd(plainBuf + 32u64) != refB || zLd(plainBuf + 40u64) != 0x2222u64) {
            rc = 22i32
        }
    }

    // 3. Fallback backward zMccArrayCopyStruct with srcSize < stride must be a no-op.
    if (rc == 0i32) {
        let guard0: UInt64 = 0xABCD_0001_0002_0003u64
        let guard1: UInt64 = 0xDCBA_0004_0005_0006u64
        zSt(plainBuf + 128u64, refA)
        zSt(plainBuf + 136u64, 0x4444u64)
        zSt(plainBuf + 136u64 + 8u64, guard0)
        zSt(plainBuf + 136u64 + 16u64, guard1)
        let _ = zMccArrayCopyStruct(structArr, plainBuf + 132u64, 8u64, structArr, plainBuf + 128u64, 8u64)
        if (zLd(plainBuf + 144u64) != guard0 || zLd(plainBuf + 152u64) != guard1) {
            rc = 23i32
        }
    }

    let _ = vmemRelease(plainBuf, 4096u64)
    let _ = vmemRelease(meta, 4096u64)
    return rc
}
