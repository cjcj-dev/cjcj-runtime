// Layer 4 (`rt_api`) — Pure-Cangjie Runtime Entrypoints & Stage-B C-ABI Exports
//
// Provides the full Layer 4 runtime entrypoint surface connecting:
//   - L0 (`rt_asm` + `rt_sys`)
//   - L1 (`rt_mem` + `rt_obj`)
//   - L2 (`rt_zgc`)
//   - L3 (`rt_sched`)
//
// Exports `@C` symbols under the `CJCJ_MRT_*` / `CJCJ_MCC_*` prefix during Stage-B
// host-linked testing (preventing symbol hijacking of the host `v0.0.6` runtime before
// `--freestanding` PR-4 lands). In Stage-B standalone `libcangjie-runtime.so` builds,
// linker `--defsym` aliases map `CJ_MCC_*` / `CJ_MRT_*` 1:1 to these exact symbols.
//
// Every single function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_api

import rt_zgc_cycle.{
    zMccLoadBarrierOnOopFieldPreloaded, zMccWriteStaticRef,
    zRuntimeSetGcStress, zRuntimeSetPoisonSlab
}

import rt_sys.{KernelTimespec, sysClockMonotonicNanos, vmemCommitAnon, vmemRelease}
import rt_asm.{asmCallFn3, asmCallFn3WithTls}
import rt_mem.{
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicLoadU64,
    atomicStoreU64,
    atomicFetchAddU64,
    atomicCasBoolU64,
    rawReadU64,
    rawReadU32,
    rawReadU8,
    rawWriteU64,
    MEMORY_ORDER_ACQUIRE,
    MEMORY_ORDER_RELEASE,
    MEMORY_ORDER_RELAXED
}
import rt_obj.{
    OBJECT_HEADER_SIZE,
    ARRAY_LENGTH_OFFSET,
    ARRAY_HEADER_SIZE,
    MAX_MANAGED_ARRAY_BYTES,
    TypeInfoRaw,
    initObjectHeaderRelease,
    typeInfoIsClassSubTypeFast,
    calculateArrayByteSize
}
import rt_zgc.{
    Z_PAGE_SIZE_SMALL,
    Z_PAGE_AGE_EDEN,
    Z_PAGE_AGE_SURVIVOR_1,
    Z_OBJECT_ALIGNMENT_SMALL_SHIFT,
    ZOffset,
    ZPointer,
    ZAddress,
    ZForwarding,
    ZAllocBuffer,
    zPageAllocObjectAtomic,
    zBarrierMakeLoadGoodNoRelocate,
    zBarrierSelfHealLoadGood,
    zBarrierSelfHealStoreGood,
    zBarrierIsStoreGoodFastPath,
    zBarrierStoreFastOnHeapOopField,
    Z_STORE_BARRIER_NEEDS_FLUSH,
    zStoreBarrierBufferPop,
    zStoreBarrierBufferPending,
    zStoreBarrierBufferClear,
    zGlobalsIsHeapAddress,
    g_cjStoreGoodMask
}
import rt_sched.{
    LWT_DATA_BYTES,
    HandshakeOperation,
    HandshakeTargetMutator,
    HandshakeState,
    handshakeEnterSafe,
    handshakeLeaveSafe,
    executeHandshakeAll,
    processorEnqueueLocal,
    processorPopLocal,
    prunqNextPtr,
    prunqDequePtr,
    stealTop,
    g_schedManagerAbi,
    CJTHREAD_KEYS_MAX,
    schedLiveCJThreadAttrInit,
    schedLiveCJThreadAttrSpecificSet,
    schedLiveCleanCurrentKeys,
    schedLiveCJThreadNew,
    schedLiveSetPoisonSlab
}
import rt_sync.syncLockdepInitFromEnvStr

// =============================================================================
// 1. Lifecycle & Boot Telemetry
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiIsInitialized(): Bool {
    // The control slab may disappear concurrently with this query.
    let users = atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_runtimeUsers) })
    return users != 0u32 && users != RT_TRANSITION
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiInit(): Bool {
    return rtInitConfigured(0u64, 0u64, 0u64) == RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiShutdown(): Bool {
    return rtApiStateShutdown()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiHeapBase(): UInt64 {
    return g_heapBaseAddr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiHeapSize(): UInt64 {
    return g_heapBytes
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiBootPid(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_BOOT_PID), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiBootTid(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_BOOT_TID), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiBootTlsBase(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_BOOT_TLS), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiUptimeNanos(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    let now = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(ctrlBytePtr(OFF_SCRATCH_TS)) })
    let boot = atomicLoadU64(rtApiCounterPtr(CNT_BOOT_NS), MEMORY_ORDER_RELAXED)
    if (now <= boot) {
        return 0u64
    }
    return now - boot
}

// =============================================================================
// 2. Object & Array Allocation (TLAB 8 KiB Progressive Zero -> ZPage Slow Path
//    + Atomic Release `StateWord` Header Publication)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiAlignUp8(n: UInt64): UInt64 {
    let rem = n & 7u64
    if (rem == 0u64) {
        return n
    }
    let add = 8u64 - rem
    if (n > 0xFFFF_FFFF_FFFF_FFFFu64 - add) {
        return 0u64
    }
    return n + add
}

// Allocates `sizeBytes` (8B-aligned, zeroed) from the current TLAB or Eden ZPage.
// Returns 0 on uninitialized runtime, overflow, or OOM.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiAllocRawZeroed(sizeBytes: UInt64): UInt64 {
    if (!rtApiIsInitialized() || sizeBytes == 0u64 || sizeBytes > Z_PAGE_SIZE_SMALL) {
        return 0u64
    }
    let aligned = rtApiAlignUp8(sizeBytes)
    if (aligned == 0u64 || aligned > Z_PAGE_SIZE_SMALL) {
        return 0u64
    }

    futexMutexLock(rtApiLockPtr())

    // Fast path: bump-pointer + 8 KiB progressive zeroing inside `ZAllocBuffer`.
    var tlab = unsafe { rtApiTlabPtr().read() }
    var addr = tlab.allocate(aligned)
    if (addr == 0u64 && aligned <= RT_API_TLAB_SLICE_BYTES) {
        // Refill a fresh 64 KiB progressive-zero TLAB slice from Eden Page 0.
        let _ = tlab.retire(false)
        let refillAddr = zPageAllocObjectAtomic(rtApiEdenPagePtr(), RT_API_TLAB_SLICE_BYTES, g_heapBaseAddr)
        if (refillAddr != 0u64) {
            let _ = tlab.fillProgressive(refillAddr, RT_API_TLAB_SLICE_BYTES)
            addr = tlab.allocate(aligned)
        }
    }
    if (addr == 0u64) {
        // Large or overflowed TLAB request: allocate directly from Eden ZPage.
        tlab.recordSlowAllocation()
        addr = zPageAllocObjectAtomic(rtApiEdenPagePtr(), aligned, g_heapBaseAddr)
    }
    unsafe { rtApiTlabPtr().write(tlab) }

    futexMutexUnlock(rtApiLockPtr())

    if (addr != 0u64) {
        let _ = atomicFetchAddU64(rtApiCounterPtr(CNT_ALLOCATED_BYTES), aligned)
        let _ = atomicFetchAddU64(rtApiCounterPtr(CNT_ALLOC_COUNT), 1u64)
    }
    return addr
}

// Pure-Cangjie `MCC_NewObject` (`CompilerCalls.cpp:125-136`):
// Allocates zeroed storage and release-publishes the 8-byte `StateWord` header.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiNewObject(klass: CPointer<TypeInfoRaw>, totalBytes: UInt32): UInt64 {
    if (klass.isNull() || UInt64(totalBytes) < UInt64(OBJECT_HEADER_SIZE)) {
        return 0u64
    }
    let objAddr = rtApiAllocRawZeroed(UInt64(totalBytes))
    if (objAddr == 0u64) {
        return 0u64
    }
    unsafe {
        initObjectHeaderRelease(UIntNative(objAddr), UInt64(klass.toUIntNative()), false)
    }
    return objAddr
}

// Pure-Cangjie `MCC_NewArray` (`CompilerCalls.cpp:170-258`):
// Overflow-checked `calculateArrayByteSize`, 16-byte `MArray` header (`StateWord@0`, `length@8`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiNewArray(arrayTi: CPointer<TypeInfoRaw>, nElems: Int64, elemBytes: UInt32): UInt64 {
    if (arrayTi.isNull() || nElems < 0) {
        return 0u64
    }
    let totalBytes = calculateArrayByteSize(nElems, elemBytes, MAX_MANAGED_ARRAY_BYTES)
    if (totalBytes == 0u64 || totalBytes < UInt64(ARRAY_HEADER_SIZE)) {
        return 0u64
    }
    let arrAddr = rtApiAllocRawZeroed(totalBytes)
    if (arrAddr == 0u64) {
        return 0u64
    }
    // Write `length` at +8 before release-publishing `StateWord` at +0 (`BaseObject.h:89-109`).
    rawWriteU64(arrAddr + UInt64(ARRAY_LENGTH_OFFSET), UInt64(nElems))
    unsafe {
        initObjectHeaderRelease(UIntNative(arrAddr), UInt64(arrayTi.toUIntNative()), false)
    }
    return arrAddr
}

// Compiler-call ABI for generic arrays: derive the component width from the
// emitted array TypeInfo, then allocate from the rt_api-owned heap.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiNewArrayDefault(arrayTiAddr: UInt64, nElems: Int64): UInt64 {
    if (arrayTiAddr == 0u64) {
        return 0u64
    }
    let component = rawReadU64(arrayTiAddr + 64u64)
    var width = rawReadU32(arrayTiAddr + 12u64)
    if (component != 0u64) {
        let componentWidth = rawReadU32(component + 12u64)
        if (componentWidth != 0u32) {
            width = componentWidth
        }
    }
    if (width == 0u32) {
        width = 8u32
    }
    let ti = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(arrayTiAddr)) }
    return rtApiNewArray(ti, nElems, width)
}

// =============================================================================
// 3. Object Header & L14 Lock-Free TypeInfo Queries
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetObjClass(objAddr: UInt64): CPointer<TypeInfoRaw> {
    if (objAddr == 0u64) {
        return CPointer<TypeInfoRaw>()
    }
    let wordPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(objAddr)) }
    let rawWord = atomicLoadU64(wordPtr, MEMORY_ORDER_ACQUIRE)
    let tiAddr = rawWord & 0x0000_FFFF_FFFF_FFFFu64
    if (tiAddr == 0u64) {
        return CPointer<TypeInfoRaw>()
    }
    unsafe {
        let raw = CPointer<UInt8>() + Int64(tiAddr)
        return CPointer<TypeInfoRaw>(raw)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiIsSubType(sub: CPointer<TypeInfoRaw>, sup: CPointer<TypeInfoRaw>): Bool {
    return unsafe { typeInfoIsClassSubTypeFast(sub, sup) }
}

// =============================================================================
// 4. ZGC Colored-Pointer Load / Store Barriers & Relocation Forwarding
// =============================================================================

// Reads a heap reference slot through the ZGC load barrier (remaps via `ZForwardingTable`
// and CAS self-heals the slot in place if the stored pointer had a bad load color).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiReadRefField(slotAddr: UInt64): UInt64 {
    if (slotAddr == 0u64) {
        return 0u64
    }
    return rtApiLoadBarrierPreloaded(rawReadU64(slotAddr), slotAddr)
}

// Static slots use the same colored encoding as heap fields. Bootstrap
// callers can also supply a plain address before a live heap is installed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiReadStaticRef(fieldAddr: UInt64): UInt64 {
    if (fieldAddr == 0u64) { return 0u64 }
    let raw = rawReadU64(fieldAddr)
    if (raw < (1u64 << 48u64)) {
        return if (raw < 65536u64) { 0u64 } else { raw }
    }
    return rtApiLoadBarrierPreloaded(raw, fieldAddr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiWriteStaticRef(ref: UInt64, fieldAddr: UInt64): UInt64 {
    if (fieldAddr != 0u64) {
        let stored = if (ref == 0u64) {
            0u64
        } else if (g_heapBaseAddr != 0u64 && ref >= g_heapBaseAddr && ref < g_heapBaseAddr + g_heapBytes) {
            g_colorState.storeGood(ZAddress.make(ref)).raw
        } else if (zGlobalsIsHeapAddress(ref)) {
            return zMccWriteStaticRef(ref, fieldAddr)
        } else {
            ref
        }
        rawWriteU64(fieldAddr, stored)
    }
    return 0u64
}

// Preloaded slow-path load barrier (`CompilerCalls.cpp:76-79`):
// Consumes `preloadedRaw` observed by compiled code, remaps if needed, and self-heals `*slotAddr`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLoadBarrierPreloaded(preloadedRaw: UInt64, slotAddr: UInt64): UInt64 {
    if (preloadedRaw == 0u64 || zGlobalsIsHeapAddress(preloadedRaw)) { return preloadedRaw }
    let shifted = preloadedRaw >> 16u64
    // The bootstrap arena is also published in the global heap ranges.
    // Its colored pointers must use its own forwarding tables first.
    if (g_heapBaseAddr == 0u64 || shifted - g_heapBaseAddr >= g_heapBytes) {
        if (shifted == 0u64) { return 0u64 }
        if (g_heapBaseAddr != 0u64 && preloadedRaw < g_heapBytes) {
            return g_heapBaseAddr + preloadedRaw
        }
        return zMccLoadBarrierOnOopFieldPreloaded(preloadedRaw, slotAddr)
    }
    let observed = ZPointer.make(preloadedRaw)
    if (g_colorState.isLoadGoodOrNull(observed)) { return shifted }
    let good = zBarrierMakeLoadGoodNoRelocate(observed, g_youngFwdTable, g_oldFwdTable, g_colorState)
    if (slotAddr != 0u64) {
        let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(slotAddr)) }
        let healPtr = g_colorState.loadGood(good, observed)
        let _ = zBarrierSelfHealLoadGood(slotPtr, observed, healPtr, false, g_colorState)
    }
    return good.raw
}

// Drains all buffered store-barrier entries (`ZStoreBarrierBuffer`) and updates flush telemetry.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiFlushStoreBarrierBuffer(): UInt64 {
    if (!rtApiIsInitialized() || g_storeBarrierBuf.isNull()) {
        return 0u64
    }
    var drained: UInt64 = 0u64
    while (zStoreBarrierBufferPending(g_storeBarrierBuf) > 0u64) {
        let popped = zStoreBarrierBufferPop(g_storeBarrierBuf)
        if (!popped.ok) {
            break
        }
        // Upgrade/remap stale entry slot to `storeGood` via `zBarrierSelfHealStoreGood`
        // (even if the slot was already `loadGood` while remaining `storeBad`).
        let prevZ = ZPointer.make(popped.entry.prev)
        if (popped.entry.slotPtr != 0u64 && !prevZ.isNullAny()) {
            let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(popped.entry.slotPtr)) }
            let good = zBarrierMakeLoadGoodNoRelocate(
                prevZ, g_youngFwdTable, g_oldFwdTable, g_colorState)
            let heal = if (!good.isNull()) {
                g_colorState.storeGood(good)
            } else {
                g_colorState.colorNull()
            }
            let _ = zBarrierSelfHealStoreGood(slotPtr, prevZ, heal, g_colorState)
        }
        drained = drained + 1u64
    }
    zStoreBarrierBufferClear(g_storeBarrierBuf)
    if (drained > 0u64) {
        let _ = atomicFetchAddU64(rtApiCounterPtr(CNT_STORE_FLUSHES), 1u64)
    }
    return drained
}

// Returns true iff `*slotAddr` currently carries `storeGood` color bits under active `ZColorState`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiIsSlotStoreGood(slotAddr: UInt64): Bool {
    if (!rtApiIsInitialized() || slotAddr == 0u64) {
        return false
    }
    return zBarrierIsStoreGoodFastPath(ZPointer.make(rawReadU64(slotAddr)), g_colorState)
}

// Store barrier (`CompilerCalls.cpp:87-90`): fast check -> `ZStoreBarrierBuffer` -> slow flush.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiStoreBarrierOnHeapField(slotAddr: UInt64): UInt8 {
    if (!rtApiIsInitialized() || slotAddr == 0u64) {
        return 0u8
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(slotAddr)) }
    let status = zBarrierStoreFastOnHeapOopField(slotPtr, true, g_storeBarrierBuf, g_colorState)
    if (status == Z_STORE_BARRIER_NEEDS_FLUSH) {
        let _ = rtApiFlushStoreBarrierBuffer()
        let _ = zBarrierStoreFastOnHeapOopField(slotPtr, true, g_storeBarrierBuf, g_colorState)
    }
    return status
}

// Full colored heap reference store (`MCC_WriteRefField`): runs store barrier then writes `storeGood`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiWriteRefField(slotAddr: UInt64, targetObjAddr: UInt64): Unit {
    if (slotAddr == 0u64) {
        return
    }
    let isLocalSlot = g_heapBaseAddr != 0u64 &&
        slotAddr >= g_heapBaseAddr && slotAddr < g_heapBaseAddr + g_heapBytes
    if (isLocalSlot) {
        let _ = rtApiStoreBarrierOnHeapField(slotAddr)
    }
    let colored = if (targetObjAddr == 0u64) {
        ZPointer.nullPtr()
    } else if (g_heapBaseAddr != 0u64 && targetObjAddr >= g_heapBaseAddr &&
        targetObjAddr < g_heapBaseAddr + g_heapBytes) {
        g_colorState.storeGood(ZAddress.make(targetObjAddr))
    } else if (zGlobalsIsHeapAddress(targetObjAddr)) {
        ZPointer.make((targetObjAddr << 16u64) | g_cjStoreGoodMask)
    } else {
        ZPointer.make(targetObjAddr)
    }
    rawWriteU64(slotAddr, colored.raw)
}

// Relocates an Eden object to Survivor Page 1 and publishes its forwarding entry in `ZForwardingTable`
// so subsequent load barriers transparently remap & self-heal stale pointers!
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiRelocateEdenObject(srcObjAddr: UInt64, objBytes: UInt64): UInt64 {
    if (!rtApiIsInitialized() || srcObjAddr == 0u64 || objBytes < UInt64(OBJECT_HEADER_SIZE)) {
        return 0u64
    }
    let aligned = rtApiAlignUp8(objBytes)
    if (aligned == 0u64 || aligned > Z_PAGE_SIZE_SMALL) {
        return 0u64
    }
    futexMutexLock(rtApiLockPtr())

    if (!g_edenFwdInstalled) {
        let fwdBuf = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_FWD_ENTRIES)) }
        let f = ZForwarding.fromBuffer(
            ZOffset.make(0u64),
            Z_PAGE_SIZE_SMALL,
            Z_OBJECT_ALIGNMENT_SMALL_SHIFT,
            fwdBuf,
            256u64,
            Z_PAGE_AGE_EDEN,
            Z_PAGE_AGE_SURVIVOR_1
        )
        unsafe { rtApiEdenFwdPtr().write(f) }
        let _ = g_youngFwdTable.insert(rtApiEdenFwdPtr())
        g_edenFwdInstalled = true
    }

    let dstObjAddr = zPageAllocObjectAtomic(rtApiSurvivorPagePtr(), aligned, g_heapBaseAddr)
    if (dstObjAddr == 0u64) {
        futexMutexUnlock(rtApiLockPtr())
        return 0u64
    }

    // Copy object payload words (header + body) into Survivor Page 1.
    var off: UInt64 = 0u64
    while (off < aligned) {
        rawWriteU64(dstObjAddr + off, rawReadU64(srcObjAddr + off))
        off = off + 8u64
    }

    // Publish forwarding mapping `(srcOffset -> dstOffset)` in `ZForwarding`
    // (constant shift `Z_OBJECT_ALIGNMENT_SMALL_SHIFT` avoids runtime shift-check exception!).
    let srcOffset = g_colorState.addressToOffset(ZAddress.make(srcObjAddr))
    let dstOffset = g_colorState.addressToOffset(ZAddress.make(dstObjAddr))
    let f = unsafe { rtApiEdenFwdPtr().read() }
    let fromIdx = (srcOffset.raw - f.startOffset) >> Z_OBJECT_ALIGNMENT_SMALL_SHIFT
    let (_, startCursor) = f.findIndex(fromIdx)
    let _ = f.insertIndex(fromIdx, dstOffset, startCursor)

    futexMutexUnlock(rtApiLockPtr())
    return dstObjAddr
}

// =============================================================================
// 5. GC Minor Cycle & Acyclic `ZRuntimeCallbacks` Handshake Dispatch (`L2 <-> L3`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiEnterSafe(mutatorIdx: UInt64): Bool {
    if (!rtApiIsInitialized() || mutatorIdx >= RT_API_MAX_MUTATORS) {
        return false
    }
    if (!zRuntimeCallbacksIsWired(rtApiCallbacksPtr())) {
        return false
    }
    handshakeEnterSafe(rtApiHandshakeStatePtr(mutatorIdx))
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLeaveSafe(mutatorIdx: UInt64): Bool {
    if (!rtApiIsInitialized() || mutatorIdx >= RT_API_MAX_MUTATORS) {
        return false
    }
    if (!zRuntimeCallbacksIsWired(rtApiCallbacksPtr())) {
        return false
    }
    handshakeLeaveSafe(rtApiHandshakeStatePtr(mutatorIdx))
    return true
}

// Executes a generational minor GC phase transition through the wired `ZRuntimeCallbacks`:
//   1. Fail-closed check that `ZRuntimeCallbacks` is wired;
//   2. Drain `ZStoreBarrierBuffer`;
//   3. Flip young mark & relocate colors (`ZColorState.flipYoungMarkStart` + `flipYoungRelocateStart`);
//   4. Publish updated masks to `ThreadGCDataMasks`;
//   5. Issue unified concurrent handshake across all registered mutators (`rt_sched.executeHandshakeAll`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiRequestMinorCycle(): UInt64 {
    if (!rtApiIsInitialized()) {
        return 0u64
    }
    let cb = rtApiCallbacksPtr()
    if (!zRuntimeCallbacksIsWired(cb)) {
        return 0u64
    }

    futexMutexLock(rtApiLockPtr())
    let _ = rtApiFlushStoreBarrierBuffer()
    g_colorState.flipYoungMarkStart()
    g_colorState.flipYoungRelocateStart()
    g_colorState.publishToThreadMasks(rtApiThreadMasksPtr())

    let _ = zRuntimeCallbacksRecordCall(cb)
    let opSlot = unsafe { CPointer<HandshakeOperation>(ctrlBytePtr(OFF_HANDSHAKE_OP)) }
    let states = unsafe { CPointer<CPointer<HandshakeState>>(ctrlBytePtr(OFF_HSTATE_PTRS)) }
    let scratch = unsafe { CPointer<CPointer<HandshakeState>>(ctrlBytePtr(OFF_HSTATE_SCRATCH)) }
    let requester = unsafe { CPointer<HandshakeTargetMutator>(ctrlBytePtr(OFF_REQUESTER_MUT)) }
    let completedPtr = rtApiCounterPtr(CNT_HANDSHAKES_DONE)
    let targets = executeHandshakeAll(
        opSlot,
        rtApiPhaseSyncHandshakeClosure,
        CPointer<Unit>(completedPtr),
        states,
        scratch,
        RT_API_MAX_MUTATORS,
        requester,
        requester,
        rtApiPollRegPtr(),
        4u32
    )
    atomicStoreU64(rtApiCounterPtr(CNT_LAST_HANDSHAKE_TARGETS), targets, MEMORY_ORDER_RELEASE)
    let gcNum = atomicFetchAddU64(rtApiCounterPtr(CNT_GC_COUNT), 1u64) + 1u64
    futexMutexUnlock(rtApiLockPtr())
    return gcNum
}

// =============================================================================
// 6. L3 Scheduler Task Queue Integration (`ProcessorRunQueue` + Chase-Lev Deque)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiOverflowPush(taskToken: UInt64): Bool {
    let lock = rtApiOverflowLockPtr()
    futexMutexLock(lock)
    let slab = g_ctrlSlabAddr
    var buf = rawReadU64(slab + OFF_OVERFLOW_BUF)
    var cap = rawReadU64(slab + OFF_OVERFLOW_CAP)
    var head = rawReadU64(slab + OFF_OVERFLOW_HEAD)
    let countPtr = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_OVERFLOW_COUNT)) }
    let count = atomicLoadU64(countPtr, MEMORY_ORDER_RELAXED)
    if (count == cap) {
        let newCap = if (cap == 0u64) { 512u64 } else { cap << 1u64 }
        let newBuf = vmemCommitAnon(newCap * 8u64)
        if (newBuf == 0u64) {
            futexMutexUnlock(lock)
            return false
        }
        if (buf != 0u64 && cap != 0u64) {
            let mask = cap - 1u64
            var i = 0u64
            while (i < count) {
                rawWriteU64(newBuf + i * 8u64, rawReadU64(buf + ((head + i) & mask) * 8u64))
                i += 1u64
            }
            let _ = vmemRelease(buf, cap * 8u64)
        }
        buf = newBuf
        cap = newCap
        head = 0u64
        rawWriteU64(slab + OFF_OVERFLOW_BUF, buf)
        rawWriteU64(slab + OFF_OVERFLOW_CAP, cap)
        rawWriteU64(slab + OFF_OVERFLOW_HEAD, 0u64)
    }
    let idx = (head + count) & (cap - 1u64)
    rawWriteU64(buf + idx * 8u64, taskToken)
    atomicStoreU64(countPtr, count + 1u64, MEMORY_ORDER_RELEASE)
    futexMutexUnlock(lock)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiOverflowPop(): UInt64 {
    let countPtr = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_OVERFLOW_COUNT)) }
    if (atomicLoadU64(countPtr, MEMORY_ORDER_ACQUIRE) == 0u64) {
        return 0u64
    }
    let lock = rtApiOverflowLockPtr()
    futexMutexLock(lock)
    let count = atomicLoadU64(countPtr, MEMORY_ORDER_RELAXED)
    if (count == 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let slab = g_ctrlSlabAddr
    let buf = rawReadU64(slab + OFF_OVERFLOW_BUF)
    let cap = rawReadU64(slab + OFF_OVERFLOW_CAP)
    let head = rawReadU64(slab + OFF_OVERFLOW_HEAD)
    let tok = rawReadU64(buf + head * 8u64)
    rawWriteU64(slab + OFF_OVERFLOW_HEAD, (head + 1u64) & (cap - 1u64))
    atomicStoreU64(countPtr, count - 1u64, MEMORY_ORDER_RELEASE)
    futexMutexUnlock(lock)
    return tok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiSpawnTask(taskToken: UInt64, isResched: Bool): Bool {
    if (taskToken == 0u64 || !rtRetainRuntime()) {
        return false
    }
    // Charge before publication: a thief can consume the token immediately.
    let _ = atomicFetchAddU64(rtApiCounterPtr(CNT_ACTIVE_TASKS), 1u64)
    let rq = rtApiRunQueuePtr()
    let overflow = processorEnqueueLocal(rq, taskToken, isResched)
    if (overflow == 0u64) {
        return true
    }
    // Spill the displaced task (which may be a previously accepted runnext task!)
    // to the growable overflow queue so no accepted task is ever dropped.
    if (rtApiOverflowPush(overflow)) {
        return true
    }
    // OOM fallback: restore displaced runnext if possible so only the new task is rejected.
    if (!isResched && overflow != taskToken) {
        let _ = atomicCasBoolU64(prunqNextPtr(rq), taskToken, overflow)
    }
    rtApiDecActiveTasks()
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiDecActiveTasks(): Unit {
    let ptr = rtApiCounterPtr(CNT_ACTIVE_TASKS)
    while (true) {
        let cur = atomicLoadU64(ptr, MEMORY_ORDER_RELAXED)
        if (cur == 0u64) {
            return
        }
        if (atomicCasBoolU64(ptr, cur, cur - 1u64)) {
            rtReleaseRuntime()
            return
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiPopLocalTask(): UInt64 {
    if (!rtRetainRuntime()) {
        return 0u64
    }
    var tok = processorPopLocal(rtApiRunQueuePtr())
    if (tok == 0u64) {
        tok = rtApiOverflowPop()
    }
    if (tok != 0u64) {
        rtApiDecActiveTasks()
    }
    rtReleaseRuntime()
    return tok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiStealTask(): UInt64 {
    if (!rtRetainRuntime()) {
        return 0u64
    }
    let sr = stealTop(prunqDequePtr(rtApiRunQueuePtr()))
    var tok = if (sr.status == 0) { sr.item } else { 0u64 }
    if (tok == 0u64) {
        tok = rtApiOverflowPop()
    }
    if (tok != 0u64) {
        rtApiDecActiveTasks()
    }
    rtReleaseRuntime()
    return tok
}

// =============================================================================
// 7. Telemetry Getters
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetAllocatedHeapSize(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_ALLOCATED_BYTES), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetGCCount(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_GC_COUNT), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetHandshakesCompleted(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_HANDSHAKES_DONE), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetStoreBarrierFlushes(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_STORE_FLUSHES), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetActiveTaskCount(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    return atomicLoadU64(rtApiCounterPtr(CNT_ACTIVE_TASKS), MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiGetTlabZeroedBytes(): UInt64 {
    if (!rtApiIsInitialized()) { return 0u64 }
    let tlab = unsafe { rtApiTlabPtr().read() }
    return tlab.zeroedBytesTotal
}

// =============================================================================
// 8. C ABI Embedder Surface
//
// The `CJCJ_*` names are the Stage-B names used by the in-tree harness.  The
// unprefixed and `CJ_MRT_*` spellings below are the public embedder contract and
// deliberately forward to the same pure-Cangjie state machine.  No wrapper
// reaches into a C++ runtime object or depends on a platform syscall ABI.
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiInitWithConfig(paramPtr: UInt64): Int32 {
    if (paramPtr == 0u64 || !rtApiCheckInitConfig(paramPtr)) {
        return RT_E_ARGS
    }
    let kb = rawReadU64(paramPtr + RP_OFF_HEAP_SIZE)
    if (kb == 0u64 && rawReadU8(paramPtr + RP_OFF_HEAP_SIZE_SET) != 0u8) { return RT_E_ARGS }
    let coStackKB = rawReadU64(paramPtr + RP_OFF_CO_STACK_SIZE)
    let procNum = rawReadU32(paramPtr + RP_OFF_PROCESSOR_NUM)
    rtSetApiCoStackKB(coStackKB)
    rtSetApiProcNum(procNum)
    return rtInitConfigured(0u64, 0u64, kb)
}

// Only the executable entry owns the process exit code. RunCJTask
// returns a task handle and must not terminate its native caller.
@FastNative
foreign func exit(status: Int32): Unit

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPrepareMain(): Bool {
    // Bind the bootstrap mutator before rtStartMn detaches the bootstrap
    // carrier. Pending package initializers run inside rtManagedMain once
    // the M:N scheduler is live so top-level initializers can spawn/use timers.
    return rtEnsureMutator(g_rtBootstrapTlsAddr)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRunTaskEntry(argPtr: UInt64, _: UInt64, _: UInt64): UInt64 {
    let slot = rawReadU64(argPtr)
    let fn = rtApiTaskSlotGetFn(slot)
    let arg = rtApiTaskSlotGetArg(slot)
    let tls = unsafe { rtCarrierTls() }
    let result = asmCallFn3WithTls(fn, arg, 0u64, 0u64, tls)
    schedLiveCleanCurrentKeys()
    rtReleaseRuntime()
    let _ = rtApiTaskSlotComplete(slot, result)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiRunTaskPure(funcPtr: UInt64, argsPtr: UInt64, schedulePtr: UInt64, requireSchedule: Bool): UInt64 {
    return rtApiRunTaskWithLocalPure(funcPtr, argsPtr, schedulePtr, requireSchedule, 0u64, 0i32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiRunTaskWithLocalPure(
    funcPtr: UInt64,
    argsPtr: UInt64,
    schedulePtr: UInt64,
    requireSchedule: Bool,
    dataPtr: UInt64,
    num: Int32
): UInt64 {
    if (!rtRetainRuntime()) { return 0u64 }
    let slot = rtSubmitTaskWithLocal(funcPtr, argsPtr, schedulePtr, requireSchedule, dataPtr, num)
    // On success rtRunTaskEntry owns the reference, even after ReleaseHandle.
    if (slot == 0u64) { rtReleaseRuntime() }
    return slot
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSubmitTaskWithLocal(
    funcPtr: UInt64,
    argsPtr: UInt64,
    schedulePtr: UInt64,
    requireSchedule: Bool,
    dataPtr: UInt64,
    num: Int32
): UInt64 {
    if (funcPtr == 0u64) {
        return 0u64
    }
    if (requireSchedule && schedulePtr == 0u64) {
        return 0u64
    }
    if (num < 0i32 || UInt32(num) > CJTHREAD_KEYS_MAX) {
        return 0u64
    }
    if (num > 0i32 && dataPtr == 0u64) {
        return 0u64
    }
    var attrBuf = VArray<UInt64, $16>(repeat: 0u64)
    var attrAddr = 0u64
    if (num > 0i32) {
        attrAddr = UInt64(unsafe { CPointer<UInt64>(inout attrBuf).toUIntNative() })
        let _ = schedLiveCJThreadAttrInit(attrAddr)
        if (schedLiveCJThreadAttrSpecificSet(attrAddr, UInt32(num), dataPtr) != 0i32) {
            return 0u64
        }
    }
    let targetSch = if (schedulePtr != 0u64) { schedulePtr } else { rtEnsureEmbedderSchedule() }
    if (targetSch == 0u64) {
        return 0u64
    }
    let slot = rtApiTaskSlotAlloc(funcPtr, argsPtr)
    if (slot == 0u64) {
        return 0u64
    }
    var argBuf = VArray<UInt64, $5>(repeat: 0u64)
    argBuf[0] = slot
    let argAddr = UInt64(unsafe { CPointer<UInt64>(inout argBuf).toUIntNative() })
    let entry: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtRunTaskEntry
    if (schedLiveCJThreadNew(targetSch, attrAddr, UInt64(CPointer<Unit>(entry).toUIntNative()), argAddr, UInt32(LWT_DATA_BYTES), 0u32, 0u64) == 0u64) {
        // No task was published, so no completion can recycle a released handle.
        taskSlotRecycle(apiLiveSlab(), slot)
        return 0u64
    }
    return slot
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func InitCJRuntime(paramPtr: UInt64): Int32 {
    return rtApiInitWithConfig(paramPtr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func FiniCJRuntime(): Int32 {
    return if (rtApiShutdown()) { RT_E_OK } else { RT_E_FAILED }
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_CjRuntimeInit(): Int32 {
    rtSetApiCoStackKB(0u64)
    rtSetApiProcNum(0u32)
    return rtInitConfigured(0u64, 0u64, 0u64)
}

@FastNative
foreign func getenv(name: UInt64): UInt64

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_CjRuntimeInitWithConfigV1(entriesPtr: UInt64, count: UInt64): Int32 {
    if ((count > 0u64 && entriesPtr == 0u64) || count > RT_API_CMD_ARGS_MAX) {
        return RT_E_ARGS
    }
    rtSetApiCoStackKB(0u64)
    rtSetApiProcNum(0u32)
    return rtInitConfigured(entriesPtr, count, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInitConfigured(entriesPtr: UInt64, count: UInt64, apiKB: UInt64): Int32 {
    // RuntimeConfigEntryV1 is a pair of NUL-terminated strings. The
    // environment takes precedence over the executable's embedded value.
    var key: VArray<UInt8, $11> = [99, 106, 72, 101, 97, 112, 83, 105, 122, 101, 0] // cjHeapSize
    let name = UInt64(unsafe { CPointer<UInt8>(inout key).toUIntNative() })
    var value = unsafe { getenv(name) }
    var i = 0u64
    while (value == 0u64 && i < count) {
        let entry = entriesPtr + i * 16u64
        let k = rawReadU64(entry)
        if (rtApiCStrLen(k) == 10u64 && rtApiCStrFindSubstr(k, 10u64, name, 0u64) == 0) {
            value = rawReadU64(entry + 8u64)
        }
        i += 1u64
    }
    let kb = if (value != 0u64) { rtApiParseSizeFromEnv(value) } else { apiKB }
    let minKB = Z_PAGE_SIZE_SMALL >> 10u64
    if ((value != 0u64 || kb != 0u64) && (kb < minKB || kb > (1u64 << 31u64))) {
        return RT_E_ARGS
    }
    var stressKey: VArray<UInt8, $15> = [67, 74, 67, 74, 95, 71, 67, 95, 83, 84, 82, 69, 83, 83, 0] // CJCJ_GC_STRESS
    let stressVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout stressKey).toUIntNative())) }
    if (stressVal != 0u64) {
        zRuntimeSetGcStress(rtApiParsePosNumFromEnv(stressVal))
    }
    var poisonKey: VArray<UInt8, $17> = [67, 74, 67, 74, 95, 80, 79, 73, 83, 79, 78, 95, 83, 76, 65, 66, 0] // CJCJ_POISON_SLAB
    let poisonVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout poisonKey).toUIntNative())) }
    if (poisonVal != 0u64) {
        let enabled = rtApiParsePosNumFromEnv(poisonVal)
        zRuntimeSetPoisonSlab(enabled)
        schedLiveSetPoisonSlab(enabled)
    }
    var lockdepKey: VArray<UInt8, $16> = [67, 74, 67, 74, 95, 82, 84, 95, 76, 79, 67, 75, 68, 69, 80, 0] // CJCJ_RT_LOCKDEP
    let lockdepVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout lockdepKey).toUIntNative())) }
    if (lockdepVal != 0u64) {
        let _ = syncLockdepInitFromEnvStr(lockdepVal)
    }
    return if (rtInitStateWithHeap(kb << 10u64)) { RT_E_OK } else { RT_E_FAILED }
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_CjRuntimeStart(executePtr: UInt64): Int32 {
    if (!rtRetainRuntime()) { return RT_E_FAILED }
    // Own the runtime throughout dispatch, including parked and detached tasks.
    var result = RT_E_OK
    if (executePtr != 0u64) {
        result = if (rtPrepareMain()) { rtStartMn(executePtr) } else { RT_E_FAILED }
    }
    rtReleaseRuntime()
    return result
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func RunCJTask(funcPtr: UInt64, argsPtr: UInt64): UInt64 {
    return rtApiRunTaskPure(funcPtr, argsPtr, 0u64, false)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func RunCJTaskToSchedule(funcPtr: UInt64, argsPtr: UInt64, schedulePtr: UInt64): UInt64 {
    return rtApiRunTaskPure(funcPtr, argsPtr, schedulePtr, true)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func RunCJTaskWithLocal(funcPtr: UInt64, argsPtr: UInt64, dataPtr: UInt64, num: Int32): UInt64 {
    return rtApiRunTaskWithLocalPure(funcPtr, argsPtr, 0u64, false, dataPtr, num)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func SetCJCommandLineArgs(argc: Int32, argv: UInt64): Int32 {
    if (!rtApiIsInitialized()) {
        return RT_E_FAILED
    }
    return rtApiCmdArgsSet(argc, argv)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_SetCommandLineArgs(argc: Int32, argv: UInt64): Int32 {
    if (!rtApiIsInitialized()) {
        return RT_E_FAILED
    }
    return rtApiCmdArgsSet(argc, argv)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_GetCommandLineArgs(): UInt64 {
    return rtApiCmdArgsGet()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_CjRuntimeInit(): Int32 {
    return if (rtApiInit()) { 0i32 } else { -1i32 }
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_CjRuntimeFini(): Int32 {
    return if (rtApiShutdown()) { 0i32 } else { -1i32 }
}
