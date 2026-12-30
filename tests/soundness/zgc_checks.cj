package rt_zgc_cycle

import rt_asm.{asmRtRootSlot, RT_ROOT_SLOT_EH_TABLE}
import rt_mem.{atomicLoadAcquireU32, atomicLoadAcquireU64, atomicStoreReleaseU32, atomicStoreReleaseU64, cpuPause, futexMutexLock, futexMutexUnlock}
import rt_sys.{
    vmemCommitAnon, vmemRelease, KernelTimespec, sysNanosleep,
    osAddrWaitTimed32, SYS_ETIMEDOUT
}
import rt_obj.{
    TI64_TYPE_OFFSET, TI64_INSTANCE_SIZE_OFFSET, TI64_SOURCE_GENERIC_OFFSET,
    TI64_FLAG_OFFSET, TI64_GCTIB_OFFSET,
    TYPE_KIND_RAWARRAY, TYPE_KIND_CLASS, ARRAY_HEADER_SIZE
}
import rt_sched.{
    schedLiveMccSetCurrentCJThreadObject, schedLiveMccGetCurrentCJThreadObject,
    schedLiveReleaseFallbackTlsSlot
}
import rt_zgc.{
    zU64ToBytePtr, zMarkTlsIsEmpty, zMarkStripeSetPopulation,
    zGlobalsClearHeapRanges, zGlobalsPublishHeapRange, Z_MAX_VIRTUAL_RESERVATIONS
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

// Regression test for Wave-2B1 Bug #1: RT_ROOT_SLOT_EH_TABLE slots for non-M:N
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

// Regression test: zMarkObjectGlobal marks directly into global ZMarkStripeSet
// without touching ZH_DRIVER_TLS, and zGlobalsPublishHeapRange returns false on >100.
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
    if (obj == 0u64) {
        let _ = vmemRelease(ti, 256u64)
        return 3i32
    }
    // Advance young seq to simulate mark start so obj's page is markable (not allocating).
    let prevSeq = zLd(h + ZH_YOUNG_SEQ)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq + 1u64)
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_MARK)
    let driverYoungTls = zTlsOf(h + ZH_DRIVER_TLS, 0u64)
    let beforeStripes = zMarkStripeSetPopulation(zMarkSetOf(h, 0u64))
    zMarkObjectGlobal(h, obj)
    let afterStripes = zMarkStripeSetPopulation(zMarkSetOf(h, 0u64))
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    zStRel(h + ZH_YOUNG_SEQ, prevSeq)

    // Must publish into global stripe set and leave driver TLS untouched.
    if (!zMarkTlsIsEmpty(driverYoungTls) || afterStripes <= beforeStripes) {
        let _ = vmemRelease(ti, 256u64)
        return 4i32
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
