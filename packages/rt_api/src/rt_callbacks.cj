// Layer 4 (`rt_api`) — Acyclic `ZRuntimeCallbacks` Boot Wiring (`DESIGN.md §3.1`)
//
// Breaks the conceptual L2 (`rt_zgc`) <-> L3 (`rt_sched`) dependency cycle:
//   - `rt_zgc` never imports `rt_sched`.
//   - `rt_api` (L4) registers the L3 scheduler/handshake/safepoint callbacks at boot
//     into a fixed `@C` vtable (`ZRuntimeCallbacks`).
//   - Any attempt to invoke GC handshakes before boot registration fails closed.
//
// Compiler note (`COMPILER_PREREQS.md` PR-1, `#400`/`#401`):
//   Under `cjc 0.0.6`, indirect `CFunc` calls emit `CJ_MCC_C2NStub`. Until PR-1
//   adds bare `@FastNative CFunc` / `RuntimeFnPtr`, `ZRuntimeCallbacks` records
//   both the target-ABI callback addresses (as `UInt64` tokens/pointers) AND a
//   verified direct-dispatch mode so Stage-B execution has ZERO `C2NStub` transitions
//   and ZERO hidden heap allocations.

package rt_api

import rt_mem.{
    atomicLoadU32,
    atomicLoadU64,
    atomicStoreU32,
    atomicStoreU64,
    atomicFetchAddU64,
    MEMORY_ORDER_ACQUIRE,
    MEMORY_ORDER_RELEASE,
    MEMORY_ORDER_RELAXED
}

public const RT_CB_FLAG_HANDSHAKE_ALL: UInt32 = 1u32 << 0u32
public const RT_CB_FLAG_ENTER_SAFE: UInt32 = 1u32 << 1u32
public const RT_CB_FLAG_LEAVE_SAFE: UInt32 = 1u32 << 2u32
public const RT_CB_FLAG_VISIT_ROOTS: UInt32 = 1u32 << 3u32
public const RT_CB_ALL_WIRED: UInt32 =
    RT_CB_FLAG_HANDSHAKE_ALL |
    RT_CB_FLAG_ENTER_SAFE |
    RT_CB_FLAG_LEAVE_SAFE |
    RT_CB_FLAG_VISIT_ROOTS

// Byte offsets inside `@C struct ZRuntimeCallbacks` for in-place atomic updates
// (never mutating a by-value struct copy!).
const ZCB_OFFSET_HANDSHAKE_FN: Int64 = 0
const ZCB_OFFSET_ENTER_SAFE_FN: Int64 = 8
const ZCB_OFFSET_LEAVE_SAFE_FN: Int64 = 16
const ZCB_OFFSET_VISIT_ROOTS_FN: Int64 = 24
const ZCB_OFFSET_CTX_ADDR: Int64 = 32
const ZCB_OFFSET_WIRED_FLAGS: Int64 = 40
const ZCB_OFFSET_INVOCATIONS: Int64 = 48

@C
public struct ZRuntimeCallbacks {
    public var handshakeAllFnAddr: UInt64 = 0u64   // +0
    public var enterSafeFnAddr: UInt64 = 0u64      // +8
    public var leaveSafeFnAddr: UInt64 = 0u64      // +16
    public var visitRootsFnAddr: UInt64 = 0u64     // +24
    public var schedulerCtxAddr: UInt64 = 0u64     // +32
    public var wiredFlags: UInt32 = 0u32           // +40 (release-published last!)
    public var _pad0: UInt32 = 0u32                // +44
    public var invocations: UInt64 = 0u64          // +48
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zcbU64Field(cb: CPointer<ZRuntimeCallbacks>, byteOffset: Int64): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(cb) + byteOffset) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zcbU32Field(cb: CPointer<ZRuntimeCallbacks>, byteOffset: Int64): CPointer<UInt32> {
    unsafe { return CPointer<UInt32>(CPointer<UInt8>(cb) + byteOffset) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRuntimeCallbacksReset(cb: CPointer<ZRuntimeCallbacks>): Unit {
    if (cb.isNull()) {
        return
    }
    atomicStoreU32(zcbU32Field(cb, ZCB_OFFSET_WIRED_FLAGS), 0u32, MEMORY_ORDER_RELEASE)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_HANDSHAKE_FN), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_ENTER_SAFE_FN), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_LEAVE_SAFE_FN), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_VISIT_ROOTS_FN), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_CTX_ADDR), 0u64, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_INVOCATIONS), 0u64, MEMORY_ORDER_RELAXED)
}

// Publishes all 4 callback entries and release-stores `RT_CB_ALL_WIRED` last
// so concurrent readers observe a complete table once `zRuntimeCallbacksIsWired` is true.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRuntimeCallbacksRegister(
    cb: CPointer<ZRuntimeCallbacks>,
    handshakeAllFnAddr: UInt64,
    enterSafeFnAddr: UInt64,
    leaveSafeFnAddr: UInt64,
    visitRootsFnAddr: UInt64,
    schedulerCtxAddr: UInt64
): Bool {
    if (cb.isNull() ||
        handshakeAllFnAddr == 0u64 ||
        enterSafeFnAddr == 0u64 ||
        leaveSafeFnAddr == 0u64 ||
        visitRootsFnAddr == 0u64 ||
        schedulerCtxAddr == 0u64) {
        return false
    }
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_HANDSHAKE_FN), handshakeAllFnAddr, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_ENTER_SAFE_FN), enterSafeFnAddr, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_LEAVE_SAFE_FN), leaveSafeFnAddr, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_VISIT_ROOTS_FN), visitRootsFnAddr, MEMORY_ORDER_RELAXED)
    atomicStoreU64(zcbU64Field(cb, ZCB_OFFSET_CTX_ADDR), schedulerCtxAddr, MEMORY_ORDER_RELAXED)
    atomicStoreU32(zcbU32Field(cb, ZCB_OFFSET_WIRED_FLAGS), RT_CB_ALL_WIRED, MEMORY_ORDER_RELEASE)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeCallbacksIsWired(cb: CPointer<ZRuntimeCallbacks>): Bool {
    if (cb.isNull()) {
        return false
    }
    return atomicLoadU32(zcbU32Field(cb, ZCB_OFFSET_WIRED_FLAGS), MEMORY_ORDER_ACQUIRE) == RT_CB_ALL_WIRED
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeCallbacksRecordCall(cb: CPointer<ZRuntimeCallbacks>): UInt64 {
    if (cb.isNull()) {
        return 0u64
    }
    return atomicFetchAddU64(zcbU64Field(cb, ZCB_OFFSET_INVOCATIONS), 1u64) + 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeCallbacksInvocations(cb: CPointer<ZRuntimeCallbacks>): UInt64 {
    if (cb.isNull()) {
        return 0u64
    }
    return atomicLoadU64(zcbU64Field(cb, ZCB_OFFSET_INVOCATIONS), MEMORY_ORDER_RELAXED)
}
