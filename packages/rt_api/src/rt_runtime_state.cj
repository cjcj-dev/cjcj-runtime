// Layer 4 (`rt_api`) — Global Off-Heap Runtime State (`CjcjRuntimeState`)
//
// Connects every layer in strict acyclic order (`L0 -> L1 -> L2 -> L3 -> L4`):
//   - L0a `rt_asm`   : hardware TLS base, CPU ticks
//   - L0b `rt_sys`   : zero-libc virtual-memory PAL / clock / pid / tid
//   - L1a `rt_mem`   : hardware atomics, `FutexMutex`, `rawMemZero`, `rawReadU64` / `rawWriteU64`
//   - L1b `rt_obj`   : 8B `StateWord`, 16B `MArray` header, 96B `TypeInfoRaw`, L14 `IsSuperReady`
//   - L2  `rt_zgc`   : `ZColorState`, `ZPage`, `ZPageTable`, `ZForwardingTable`, `ZAllocBuffer`
//                      (8 KiB progressive TLAB zeroing), `ZStoreBarrierBuffer`, load/store barriers
//   - L3  `rt_sched` : `HandshakePollRegistry`, `HandshakeTargetMutator`, `HandshakeState`,
//                      `ProcessorRunQueue` (Chase-Lev `WorkStealDeque`)
//
// Zero C++ `new`, zero libc `malloc`, zero managed heap allocations.
// Every embedded lock (`FutexMutex`) and atomic word is allocated in off-heap
// anonymous pages and addressed strictly by pointer (never whole-struct copy!).

package rt_api

import rt_asm.{asmTlsBase, asmCpuTicks}
import rt_sys.{
    KernelTimespec,
    vmemReserve,
    vmemCommitReserved,
    vmemCommitAnon,
    vmemRelease,
    sysClockMonotonicNanos,
    sysGetPid,
    sysGetTid
}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32, atomicStoreReleaseU32, atomicCasValU32, atomicFetchSubU32,
    atomicLoadU64,
    atomicStoreU64,
    atomicFetchAddU64,
    rawMemZero,
    rawReadU64,
    rawWriteU64,
    MEMORY_ORDER_ACQUIRE,
    MEMORY_ORDER_RELEASE,
    MEMORY_ORDER_RELAXED
}
import rt_zgc.{
    Z_GRANULE_SIZE,
    Z_PAGE_SIZE_SMALL,
    Z_PAGE_TYPE_SMALL,
    Z_PAGE_AGE_EDEN,
    Z_PAGE_AGE_SURVIVOR_1,
    Z_OBJECT_ALIGNMENT_SMALL_SHIFT,
    ZOffset,
    ZColorState,
    ThreadGCDataMasks,
    ZPage,
    ZPageTable,
    ZGranuleMap,
    ZAllocBuffer,
    zPageAllocObjectAtomic,
    ZForwarding,
    ZForwardingTable,
    ZStoreBarrierBuffer,
    zStoreBarrierBufferCreate,
    zStoreBarrierBufferDestroy,
    zGlobalsPublishHeapRange
}
import rt_zgc_cycle.zRuntimeConfigureHeap
import rt_sync.{syncUseNativeCarriers, syncEnterSaferegion, syncLeaveSaferegion}
import rt_sched.{
    schedAttachCarrier,
    schedDetachCarrier,
    schedInstallWorkers,
    schedLiveSetActive,
    schedLiveScheduleStopOutside,
    schedLiveScheduleExitMode,
    schedLiveKeysReset,
    g_schedManagerAbi,
    TLS_DISARMED_POLL_WORD,
    HANDSHAKE_DEFAULT_QUEUE_CAPACITY,
    HandshakePollRegistry,
    HandshakeTargetMutator,
    HandshakeState,
    HandshakeQueueNode,
    ProcessorRunQueue,
    targetMutatorInit,
    handshakeStateInit,
    processorRunQueueInit
}
import rt_loader.{loaderRegistry}
@When[os == "Linux"]
import rt_loader.elfVdsoClockGettime
@When[os == "Linux"]
import rt_sched.schedSetVdsoClock
import rt_eh.{safepointPageInit, safepointPageDestroy}

// Default Stage-B PoC heap arena: 2 x 2 MiB ZGC small pages (Page 0 = Eden, Page 1 = Survivor).
public const RT_API_DEFAULT_HEAP_PAGES: UInt64 = 2u64
public const RT_API_DEFAULT_HEAP_BYTES: UInt64 = RT_API_DEFAULT_HEAP_PAGES * Z_PAGE_SIZE_SMALL
public const RT_API_TABLE_MAX_OFFSET: UInt64 = 8u64 * Z_GRANULE_SIZE // 16 MiB granule table span
public const RT_API_TLAB_SLICE_BYTES: UInt64 = 64u64 * 1024u64       // 64 KiB progressive-zero TLAB
public const RT_API_MAX_MUTATORS: UInt64 = 4u64
public const RT_API_RUNQUEUE_CAPACITY: UInt64 = 256u64

// Backing memory layout carved from a single 64 KiB off-heap control slab (`vmemCommitAnon`)
// so every embedded lock/atomic has a fixed, address-stable pointer with 0 libc `malloc` calls.
const RT_CTRL_SLAB_BYTES: UInt64 = 64u64 * 1024u64

// Sub-allocations inside the 64 KiB control slab (all 64-byte cache-line aligned):
const OFF_LIFECYCLE_LOCK: UInt64 = 0u64       // FutexMutex (4B)
const OFF_CALLBACKS: UInt64 = 64u64           // ZRuntimeCallbacks (56B)
const OFF_THREAD_MASKS: UInt64 = 128u64       // ThreadGCDataMasks (48B)
const OFF_BOOT_TS: UInt64 = 192u64            // KernelTimespec (16B)
const OFF_SCRATCH_TS: UInt64 = 256u64         // KernelTimespec (16B)
const OFF_PAGE_EDEN: UInt64 = 320u64          // ZPage (80B)
const OFF_PAGE_SURVIVOR: UInt64 = 448u64      // ZPage (80B)
const OFF_TLAB: UInt64 = 576u64               // ZAllocBuffer (128B)
const OFF_FWD_EDEN: UInt64 = 768u64           // ZForwarding (88B)
const OFF_POLL_REG: UInt64 = 896u64           // HandshakePollRegistry (32B)
const OFF_POLL_WORDS: UInt64 = 960u64         // UInt64[RT_API_MAX_MUTATORS]
const OFF_POLL_PTRS: UInt64 = 1024u64         // CPointer<UInt64>[RT_API_MAX_MUTATORS]
const OFF_HANDSHAKE_OP: UInt64 = 1088u64      // HandshakeOperation (64B)
const OFF_REQUESTER_MUT: UInt64 = 1152u64     // HandshakeTargetMutator (64B)
const OFF_MUTATORS: UInt64 = 1280u64          // HandshakeTargetMutator[RT_API_MAX_MUTATORS] (4*64=256B)
const OFF_HSTATES: UInt64 = 1536u64           // HandshakeState[RT_API_MAX_MUTATORS] (4*64=256B)
const OFF_HSTATE_PTRS: UInt64 = 1792u64       // CPointer<HandshakeState>[RT_API_MAX_MUTATORS]
const OFF_HSTATE_SCRATCH: UInt64 = 1856u64    // CPointer<HandshakeState>[RT_API_MAX_MUTATORS]
const OFF_RUN_QUEUE: UInt64 = 2048u64         // ProcessorRunQueue (~512B)
const OFF_OVERFLOW_LOCK: UInt64 = 2624u64     // FutexMutex (4B)
const OFF_OVERFLOW_BUF: UInt64 = 2632u64      // UInt64* growable FIFO spill ring
const OFF_OVERFLOW_CAP: UInt64 = 2640u64      // UInt64 power-of-two capacity
const OFF_OVERFLOW_HEAD: UInt64 = 2648u64     // UInt64 head index
const OFF_OVERFLOW_COUNT: UInt64 = 2656u64    // UInt64 atomic queued spill count
const OFF_RQ_BACKING: UInt64 = 3072u64        // UInt64[RT_API_RUNQUEUE_CAPACITY] (2048B)
const OFF_FWD_ENTRIES: UInt64 = 6144u64       // UInt64[256] (2048B)
const OFF_PAGE_TABLE_BUF: UInt64 = 8192u64    // UInt64[8] (64B)
const OFF_YOUNG_FWD_BUF: UInt64 = 8320u64     // UInt64[8] (64B)
const OFF_OLD_FWD_BUF: UInt64 = 8448u64       // UInt64[8] (64B)
const OFF_MAIN_TLS: UInt64 = 9216u64          // ThreadLocalData
const OFF_MAIN_THREAD: UInt64 = 9728u64       // CJThread + inline argument area
const OFF_NODE_POOLS: UInt64 = 16384u64       // HandshakeQueueNode[4 * 32] (~4096B)
const OFF_COUNTERS: UInt64 = 24576u64         // Atomic UInt64 telemetry counters

// Atomic counter indices inside `OFF_COUNTERS`:
const CNT_INITIALIZED: Int64 = 0
const CNT_ALLOCATED_BYTES: Int64 = 1
const CNT_ALLOC_COUNT: Int64 = 2
const CNT_GC_COUNT: Int64 = 3
const CNT_HANDSHAKES_DONE: Int64 = 4
const CNT_STORE_FLUSHES: Int64 = 5
const CNT_ACTIVE_TASKS: Int64 = 6
const CNT_LAST_HANDSHAKE_TARGETS: Int64 = 7
const CNT_BOOT_PID: Int64 = 8
const CNT_BOOT_TID: Int64 = 9
const CNT_BOOT_NS: Int64 = 10
const CNT_BOOT_TLS: Int64 = 11
const CNT_BOOT_TICKS: Int64 = 12

// Global state pointers & ZGC value descriptors (zero heap classes!).
var g_ctrlSlabAddr: UInt64 = 0u64
// Bootstrap carrier TLD used when the host invokes a Cangjie entry directly
// before an M:N scheduler installs its own managed-thread register.
public var g_rtBootstrapTlsAddr: UInt64 = 0u64
var g_heapBaseAddr: UInt64 = 0u64
var g_heapBytes: UInt64 = 0u64
var g_heapOffsetBits: UInt64 = 40u64
var g_colorState: ZColorState = ZColorState()
var g_pageTable: ZPageTable = ZPageTable()
var g_youngFwdTable: ZForwardingTable = ZForwardingTable()
var g_oldFwdTable: ZForwardingTable = ZForwardingTable()
var g_storeBarrierBuf: CPointer<ZStoreBarrierBuffer> = CPointer<ZStoreBarrierBuffer>()
var g_edenFwdInstalled: Bool = false

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ctrlBytePtr(byteOffset: UInt64): CPointer<UInt8> {
    unsafe {
        let base = CPointer<UInt8>() + Int64(g_ctrlSlabAddr)
        return base + Int64(byteOffset)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiCounterPtr(idx: Int64): CPointer<UInt64> {
    unsafe {
        let base = CPointer<UInt64>(ctrlBytePtr(OFF_COUNTERS))
        return base + idx
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiLockPtr(): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(ctrlBytePtr(OFF_LIFECYCLE_LOCK)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiCallbacksPtr(): CPointer<ZRuntimeCallbacks> {
    return unsafe { CPointer<ZRuntimeCallbacks>(ctrlBytePtr(OFF_CALLBACKS)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiThreadMasksPtr(): CPointer<ThreadGCDataMasks> {
    return unsafe { CPointer<ThreadGCDataMasks>(ctrlBytePtr(OFF_THREAD_MASKS)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiEdenPagePtr(): CPointer<ZPage> {
    return unsafe { CPointer<ZPage>(ctrlBytePtr(OFF_PAGE_EDEN)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiSurvivorPagePtr(): CPointer<ZPage> {
    return unsafe { CPointer<ZPage>(ctrlBytePtr(OFF_PAGE_SURVIVOR)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiTlabPtr(): CPointer<ZAllocBuffer> {
    return unsafe { CPointer<ZAllocBuffer>(ctrlBytePtr(OFF_TLAB)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiEdenFwdPtr(): CPointer<ZForwarding> {
    return unsafe { CPointer<ZForwarding>(ctrlBytePtr(OFF_FWD_EDEN)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiPollRegPtr(): CPointer<HandshakePollRegistry> {
    return unsafe { CPointer<HandshakePollRegistry>(ctrlBytePtr(OFF_POLL_REG)) }
}

const RT_API_MUTATOR_STRIDE_BYTES: UInt64 = 64u64
const RT_API_HSTATE_STRIDE_BYTES: UInt64 = 48u64
const RT_API_HS_NODE_STRIDE_BYTES: UInt64 = 24u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiMutatorPtr(idx: UInt64): CPointer<HandshakeTargetMutator> {
    unsafe {
        return CPointer<HandshakeTargetMutator>(ctrlBytePtr(OFF_MUTATORS + idx * RT_API_MUTATOR_STRIDE_BYTES))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiHandshakeStatePtr(idx: UInt64): CPointer<HandshakeState> {
    unsafe {
        return CPointer<HandshakeState>(ctrlBytePtr(OFF_HSTATES + idx * RT_API_HSTATE_STRIDE_BYTES))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rtApiRunQueuePtr(): CPointer<ProcessorRunQueue> {
    return unsafe { CPointer<ProcessorRunQueue>(ctrlBytePtr(OFF_RUN_QUEUE)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func rtApiOverflowLockPtr(): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(ctrlBytePtr(OFF_OVERFLOW_LOCK)) }
}

// Reserves & commits `RT_API_DEFAULT_HEAP_BYTES` at a power-of-two ZGC `heapBase`
// (`1 << addrOffsetBits`, trying the canonical 42-bit base downwards) via the
// cross-platform virtual-memory PAL.  Native Cangjie images encode their ZGC
// static references against this fixed base.
// so every `ZAddress` is simultaneously a valid dereferenceable virtual address AND
// satisfies `addr == (offset | heapBase)` (`zAddress.inline.hpp:493-499`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtMapZgcHeapArena(sizeBytes: UInt64): Bool {
    var bits: UInt64 = 42u64
    while (bits >= 36u64) {
        let hint = 1u64 << bits
        let mapped = vmemReserve(hint, sizeBytes)
        if (mapped == hint && vmemCommitReserved(mapped, sizeBytes)) {
            g_heapBaseAddr = hint
            g_heapBytes = sizeBytes
            g_heapOffsetBits = bits
            return true
        }
        if (mapped != 0u64) {
            let _ = vmemRelease(mapped, sizeBytes)
        }
        bits = bits - 1u64
    }
    return false
}

// Handshake closure executed on every registered mutator during a minor GC phase flip:
// re-publishes active ZGC masks and bumps mutator closure counters (zero heap alloc!).
@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiPhaseSyncHandshakeClosure(
    mutator: CPointer<HandshakeTargetMutator>,
    ctx: CPointer<Unit>
): Unit {
    if (mutator.isNull()) {
        return
    }
    if (!ctx.isNull()) {
        let countPtr = CPointer<UInt64>(ctx)
        let _ = atomicFetchAddU64(countPtr, 1u64)
    }
}

// Initializes all off-heap L0/L1/L2/L3/L4 control structures.
// Returns true on fresh init, false if already initialized or OS mapping failed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiStateInit(): Bool {
    return rtApiInit()
}

// This word outlives the control slab. One reference belongs to the
// bootstrap thread. Shutdown can claim it only when no callback, task or
// finalizer startup is using the runtime. Never wait for a task here:
// the caller may be the only thread that can let it finish.
const RT_TRANSITION = 0xffff_ffffu32
var g_runtimeUsers = 0u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRetainRuntime(): Bool {
    let users = unsafe { CPointer<UInt32>(inout g_runtimeUsers) }
    while (true) {
        let n = atomicLoadAcquireU32(users)
        if (n == 0u32 || n >= RT_TRANSITION - 1u32) { return false }
        if (atomicCasValU32(users, n, n + 1u32) == n) { return true }
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtReleaseRuntime(): Unit {
    let _ = atomicFetchSubU32(unsafe { CPointer<UInt32>(inout g_runtimeUsers) }, 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInitStateWithHeap(heapBytes: UInt64): Bool {
    let users = unsafe { CPointer<UInt32>(inout g_runtimeUsers) }
    if (atomicCasValU32(users, 0u32, RT_TRANSITION) != 0u32) { return false }
    let ok = rtBuildState(heapBytes)
    atomicStoreReleaseU32(users, if (ok) { 1u32 } else { 0u32 })
    return ok
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtBuildState(heapBytes: UInt64): Bool {
    if (!zRuntimeConfigureHeap(heapBytes)) { return false }
    // 1. Allocate 64 KiB off-heap control slab via L0b `rt_sys.vmemCommitAnon`.
    let slab = vmemCommitAnon(RT_CTRL_SLAB_BYTES)
    if (slab == 0u64) {
        return false
    }
    // Borrow the unpublished slab as auxv scratch before initializing it.
    @When[os == "Linux"]
    let _ = schedSetVdsoClock(elfVdsoClockGettime(slab))
    rawMemZero(slab, RT_CTRL_SLAB_BYTES)
    g_ctrlSlabAddr = slab

    // 2. Initialize L1a `FutexMutex` and reset L4 `ZRuntimeCallbacks`.
    futexMutexInit(rtApiLockPtr())
    futexMutexInit(rtApiOverflowLockPtr())
    zRuntimeCallbacksReset(rtApiCallbacksPtr())

    // Bring up the leaf PAL state before publishing the L4 initialized flag.
    // These calls are idempotent and keep loader/safepoint ownership in their
    // respective packages instead of re-encoding platform details here.
    if (loaderRegistry() == 0u64 || safepointPageInit() == 0u64) {
        let _ = vmemRelease(slab, RT_CTRL_SLAB_BYTES)
        g_ctrlSlabAddr = 0u64
        return false
    }

    // 3. Map ZGC heap arena at power-of-two `heapBase = 1 << bits`.
    if (!rtMapZgcHeapArena(RT_API_DEFAULT_HEAP_BYTES)) {
        safepointPageDestroy()
        let _ = vmemRelease(slab, RT_CTRL_SLAB_BYTES)
        g_ctrlSlabAddr = 0u64
        return false
    }

    // 4. Initialize L2 `rt_zgc` color state, 2 MiB Eden + Survivor pages, page/forwarding tables,
    //    64 KiB progressive-zero TLAB, and StoreBarrierBuffer.
    g_colorState = ZColorState.create(g_heapOffsetBits, false)
    let _ = g_colorState.addHeapRange(g_heapBaseAddr, g_heapBaseAddr + g_heapBytes)
    g_colorState.publishToThreadMasks(rtApiThreadMasksPtr())
    let ptBuf = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_PAGE_TABLE_BUF)) }
    let yFwdBuf = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_YOUNG_FWD_BUF)) }
    let oFwdBuf = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_OLD_FWD_BUF)) }
    let slots = RT_API_TABLE_MAX_OFFSET >> 21u64
    g_pageTable = ZPageTable.fromBuffer(ptBuf, slots)
    g_youngFwdTable = ZForwardingTable()
    g_youngFwdTable.map = ZGranuleMap.fromBuffer(yFwdBuf, slots)
    g_oldFwdTable = ZForwardingTable()
    g_oldFwdTable.map = ZGranuleMap.fromBuffer(oFwdBuf, slots)
    g_edenFwdInstalled = false

    var edenPage = ZPage()
    edenPage.initPage(
        Z_PAGE_TYPE_SMALL,
        Z_PAGE_AGE_EDEN,
        ZOffset.make(0u64),
        Z_PAGE_SIZE_SMALL,
        1u32,
        0u32,
        UInt32(Z_OBJECT_ALIGNMENT_SMALL_SHIFT)
    )
    var survPage = ZPage()
    survPage.initPage(
        Z_PAGE_TYPE_SMALL,
        Z_PAGE_AGE_SURVIVOR_1,
        ZOffset.make(Z_PAGE_SIZE_SMALL),
        Z_PAGE_SIZE_SMALL,
        1u32,
        0u32,
        UInt32(Z_OBJECT_ALIGNMENT_SMALL_SHIFT)
    )
    unsafe {
        rtApiEdenPagePtr().write(edenPage)
        rtApiSurvivorPagePtr().write(survPage)
    }
    let _ = g_pageTable.insert(rtApiEdenPagePtr())
    let _ = g_pageTable.insert(rtApiSurvivorPagePtr())

    // Carve initial 64 KiB TLAB from Eden Page 0 with 8 KiB progressive zeroing.
    let tlabStartAddr = zPageAllocObjectAtomic(rtApiEdenPagePtr(), RT_API_TLAB_SLICE_BYTES, g_heapBaseAddr)
    var tlab = ZAllocBuffer.create()
    let _ = tlab.fillProgressive(tlabStartAddr, RT_API_TLAB_SLICE_BYTES)
    unsafe { rtApiTlabPtr().write(tlab) }

    g_rtBootstrapTlsAddr = g_ctrlSlabAddr + OFF_MAIN_TLS
    rawWriteU64(g_rtBootstrapTlsAddr, UInt64(unsafe { rtApiTlabPtr().toUIntNative() }))
    rawWriteU64(g_rtBootstrapTlsAddr + 56u64, UInt64(sysGetTid()))
    let mainThread = g_ctrlSlabAddr + OFF_MAIN_THREAD
    syncUseNativeCarriers(true)
    let installed = rtInstallCarrier(g_rtBootstrapTlsAddr)
    if (installed) {
        g_storeBarrierBuf = zStoreBarrierBufferCreate(g_colorState.storeGoodMask)
    }
    if (!installed || g_storeBarrierBuf.isNull()) {
        // Uninstall while the key still points to valid bootstrap TLS.
        if (installed) { rtStopFinalizerCarrier(); rtUninstallCarrier() }
        syncUseNativeCarriers(false)
        g_rtBootstrapTlsAddr = 0u64
        safepointPageDestroy()
        let _ = vmemRelease(g_heapBaseAddr, g_heapBytes)
        let _ = vmemRelease(slab, RT_CTRL_SLAB_BYTES)
        g_heapBaseAddr = 0u64
        g_heapBytes = 0u64
        g_ctrlSlabAddr = 0u64
        return false
    }
    // Publish the arena only once initialization can no longer roll it back.
    zGlobalsPublishHeapRange(g_heapBaseAddr, g_heapBaseAddr + g_heapBytes)
    // Complete the compiler-visible bootstrap TLD after the GC masks and
    // store-barrier buffer have been published.  Generated managed code reads
    // `gcData` directly from the pinned register during allocation/barriers.
    rawWriteU64(g_rtBootstrapTlsAddr + 48u64, TLS_DISARMED_POLL_WORD)
    rawWriteU64(g_rtBootstrapTlsAddr + 96u64, g_ctrlSlabAddr + OFF_THREAD_MASKS)
    rawWriteU64(
        g_ctrlSlabAddr + OFF_THREAD_MASKS + 40u64,
        UInt64(unsafe { g_storeBarrierBuf.toUIntNative() })
    )

    // 5. Initialize L3 `rt_sched` HandshakePollRegistry, mutators, HandshakeStates, and ProcessorRunQueue.
    let pollWords = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_POLL_WORDS)) }
    let pollPtrs = unsafe { CPointer<CPointer<UInt64>>(ctrlBytePtr(OFF_POLL_PTRS)) }
    let statePtrs = unsafe { CPointer<CPointer<HandshakeState>>(ctrlBytePtr(OFF_HSTATE_PTRS)) }
    let nodeStride = RT_API_HS_NODE_STRIDE_BYTES
    let poolBytes = HANDSHAKE_DEFAULT_QUEUE_CAPACITY * nodeStride

    var mIdx: UInt64 = 0u64
    while (mIdx < RT_API_MAX_MUTATORS) {
        unsafe {
            let pw = pollWords + Int64(mIdx)
            pw.write(TLS_DISARMED_POLL_WORD)
            (pollPtrs + Int64(mIdx)).write(pw)
            let mPtr = rtApiMutatorPtr(mIdx)
            let sPtr = rtApiHandshakeStatePtr(mIdx)
            targetMutatorInit(mPtr, mIdx + 1u64, 1u64, pw)
            let poolPtr = CPointer<HandshakeQueueNode>(ctrlBytePtr(OFF_NODE_POOLS + mIdx * poolBytes))
            let _ = handshakeStateInit(sPtr, mPtr, poolPtr, HANDSHAKE_DEFAULT_QUEUE_CAPACITY)
            (statePtrs + Int64(mIdx)).write(sPtr)
        }
        mIdx = mIdx + 1u64
    }
    // Generated managed fast paths dereference ThreadLocalData::mutator even
    // during direct (non-scheduled) entry execution.  Bind the bootstrap TLD
    // to the first standalone mutator once the mutator table is initialized.
    rawWriteU64(g_rtBootstrapTlsAddr + 8u64, UInt64(unsafe { rtApiMutatorPtr(0u64).toUIntNative() }))
    // Requester/VMThread descriptor for `executeHandshakeAll`
    unsafe {
        targetMutatorInit(
            CPointer<HandshakeTargetMutator>(ctrlBytePtr(OFF_REQUESTER_MUT)),
            0u64,
            1u64,
            CPointer<UInt64>()
        )
        var reg = HandshakePollRegistry()
        reg.globalSyncTriggered = 0u32
        reg.tlsPollSlots = pollPtrs
        reg.slotCount = RT_API_MAX_MUTATORS
        rtApiPollRegPtr().write(reg)
    }

    let rqBacking = unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_RQ_BACKING)) }
    let _ = processorRunQueueInit(rtApiRunQueuePtr(), rqBacking, RT_API_RUNQUEUE_CAPACITY)

    // 6. Wire acyclic L4 `ZRuntimeCallbacks` (non-zero target-ABI tokens for the 4 L3 hooks).
    let _ = zRuntimeCallbacksRegister(
        rtApiCallbacksPtr(),
        0x1001u64, // executeHandshakeAll
        0x1002u64, // handshakeEnterSafe
        0x1003u64, // handshakeLeaveSafe
        0x1004u64, // visitMutatorRoots
        UInt64(rtApiPollRegPtr().toUIntNative())
    )

    // 7. Record L0 boot telemetry (`pid`, `tid`, monotonic ns, `%fs:0` TLS base, TSC ticks).
    let bootNs = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(ctrlBytePtr(OFF_BOOT_TS)) })
    atomicStoreU64(rtApiCounterPtr(CNT_BOOT_PID), UInt64(sysGetPid()), MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_BOOT_TID), UInt64(sysGetTid()), MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_BOOT_NS), bootNs, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_BOOT_TLS), asmTlsBase(), MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_BOOT_TICKS), asmCpuTicks(), MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_ALLOCATED_BYTES), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_ALLOC_COUNT), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_GC_COUNT), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_HANDSHAKES_DONE), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_STORE_FLUSHES), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(rtApiCounterPtr(CNT_ACTIVE_TASKS), 0u64, MEMORY_ORDER_RELAXED)
    if (!rtInstallLoaderHooks()) { return false }
    schedAttachCarrier(g_rtBootstrapTlsAddr, mainThread, UInt64(sysGetTid()))
    atomicStoreU64(rtApiCounterPtr(CNT_INITIALIZED), 1u64, MEMORY_ORDER_RELEASE)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiStateShutdown(): Bool {
    if (!rtRetainRuntime()) { return false }
    let users = unsafe { CPointer<UInt32>(inout g_runtimeUsers) }
    if (unsafe { rtCarrierTls() } != g_rtBootstrapTlsAddr ||
        atomicCasValU32(users, 2u32, RT_TRANSITION) != 2u32) {
        rtReleaseRuntime()
        return false
    }
    // Drain M:N workers and finalizer callbacks while the loader, carrier key,
    // and mutator hooks are still valid, without holding locks workers may take.
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64) {
        let wasEmbedder = rtHasEmbedderSchedule()
        let token = syncEnterSaferegion()
        let _ = schedLiveScheduleStopOutside(defSch)
        let _ = schedLiveScheduleExitMode(defSch)
        rtResetEmbedderScheduleAfterExit()
        syncLeaveSaferegion(token)
        let _ = schedLiveSetActive(0u64)
        // Embedder schedules run on a dedicated carrier thread, leaving the
        // bootstrap carrier attached; detach it before clearing its TLS words.
        if (wasEmbedder) {
            schedDetachCarrier()
        }
        schedInstallWorkers(0u64, 0u64)
    }
    rtSetApiProcNum(0u32)
    rtStopFinalizerCarrier()
    schedLiveKeysReset()
    futexMutexLock(rtApiLockPtr())
    atomicStoreU64(rtApiCounterPtr(CNT_INITIALIZED), 0u64, MEMORY_ORDER_RELEASE)
    zRuntimeCallbacksReset(rtApiCallbacksPtr())
    rtUninstallLoaderHooks()
    rtUninstallCarrier()
    syncUseNativeCarriers(false)
    g_rtBootstrapTlsAddr = 0u64

    let overflowBuf = rawReadU64(g_ctrlSlabAddr + OFF_OVERFLOW_BUF)
    let overflowCap = rawReadU64(g_ctrlSlabAddr + OFF_OVERFLOW_CAP)
    if (overflowBuf != 0u64 && overflowCap != 0u64) {
        let _ = vmemRelease(overflowBuf, overflowCap * 8u64)
        rawWriteU64(g_ctrlSlabAddr + OFF_OVERFLOW_BUF, 0u64)
        rawWriteU64(g_ctrlSlabAddr + OFF_OVERFLOW_CAP, 0u64)
        rawWriteU64(g_ctrlSlabAddr + OFF_OVERFLOW_HEAD, 0u64)
        atomicStoreU64(unsafe { CPointer<UInt64>(ctrlBytePtr(OFF_OVERFLOW_COUNT)) }, 0u64, MEMORY_ORDER_RELEASE)
    }

    if (!g_storeBarrierBuf.isNull()) {
        zStoreBarrierBufferDestroy(g_storeBarrierBuf)
        g_storeBarrierBuf = CPointer<ZStoreBarrierBuffer>()
    }
    g_edenFwdInstalled = false

    let heapAddr = g_heapBaseAddr
    let heapLen = g_heapBytes
    g_heapBaseAddr = 0u64
    g_heapBytes = 0u64

    let slabAddr = g_ctrlSlabAddr
    futexMutexUnlock(rtApiLockPtr())

    g_ctrlSlabAddr = 0u64
    if (heapAddr != 0u64 && heapLen != 0u64) {
        let _ = vmemRelease(heapAddr, heapLen)
    }
    if (slabAddr != 0u64) {
        let _ = vmemRelease(slabAddr, RT_CTRL_SLAB_BYTES)
    }
    safepointPageDestroy()
    atomicStoreReleaseU32(users, 0u32)
    return true
}
