// Layer 3b (`rt_sync`) — Moving-GC Saferegion Protocol, Dekker STW Pause Gate,
// Pluggable `@NoHeapAlloc` Hooks & GC-Safe Handle Resolution.
//
// Reference C++ & HotSpot anchors:
//   - `runtime/src/Mutator/Mutator.h:60-63, 149-159, 217-273`
//     (`SaferegionState::SAFE_REGION_TRUE=0x17161514`, `SAFE_REGION_FALSE=0x03020100`,
//      `PublishLeaveSaferegion` Dekker SeqCst store+fence+observer/pause check)
//   - `runtime/src/Mutator/Mutator.inline.h:21-51` (`EnterSaferegion` / `LeaveSaferegion` nesting)
//   - `runtime/src/Mutator/Mutator.cpp:293-360` (`PreparedToPark` / `PreparedToRun`)
//   - `runtime/src/Sync/Sync.cpp:387-432, 612-615, 861-885`
//     (off-heap `waitNative` pinning + `object.resolve()` after leaving saferegion)
//
// Zero managed heap allocation, zero libc, zero `.c`/`.cpp` files, zero `CJ_MCC_C2NStub`,
// 100% `@NoHeapAlloc` & `--freestanding -O2` clean.

package rt_sync

import rt_asm.{asmCallFn3, cjTrap}
import rt_sched.schedCarrierId
import rt_sys.{
    osAddrWait32,
    osAddrWakeAll32,
    sysMmap,
    sysMunmap,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS
}
import rt_mem.{
    atomicLoadU32,
    atomicLoadAcquireU32,
    atomicStoreU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicFetchAddU32,
    atomicFetchSubU32,
    atomicFetchOrU32,
    atomicFetchAndU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    atomicFetchAddU64,
    atomicFenceSeqCst,
    cpuPause,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    MEMORY_ORDER_SEQ_CST
}

// ---------------------------------------------------------------------------
// 1. Canonical Saferegion State & Control Page Layout (`Mutator.h:60-63`)
// ---------------------------------------------------------------------------

public const SYNC_SAFEREGION_FALSE: UInt32 = 0x03020100u32
public const SYNC_SAFEREGION_TRUE: UInt32 = 0x17161514u32

// Pluggable `@C` `@NoHeapAlloc` hook signature `(arg0, ctx) -> UInt64`:
//   - enterHook(tid, ctx) -> hookToken
//   - leaveHook(hookToken, ctx) -> unused
//   - resolveHook(handleSlotAddr, ctx) -> currentObjAddr
public type SyncSaferegionHookFn = CFunc<(UInt64, UInt64) -> UInt64>

// One cache line per carrier. Keep room for the full ZGC registry + growable overflow slabs.
const SR_RETIRED: UInt64 = 0xffff_ffff_ffff_ffffu64
const SR_MAX_THREADS: UInt64 = 8192u64
const SR_THREAD_STRIDE: UInt64 = 64u64
const SR_TABLE_OFFSET: UInt64 = 128u64
const SR_REGION_BYTES: UInt64 = (SR_TABLE_OFFSET + SR_MAX_THREADS * SR_THREAD_STRIDE + 4095u64) & (!4095u64)
const SR_OVF_SLOTS: UInt64 = 1024u64
const SR_OVF_HDR_BYTES: UInt64 = 64u64
const SR_OVF_BYTES: UInt64 = (SR_OVF_HDR_BYTES + SR_OVF_SLOTS * SR_THREAD_STRIDE + 4095u64) & (!4095u64)

// Control header offsets (at `ctrl + off`):
const SR_CTRL_OFF_ENTER_HOOK: UInt64 = 0u64
const SR_CTRL_OFF_LEAVE_HOOK: UInt64 = 8u64
const SR_CTRL_OFF_RESOLVE_HOOK: UInt64 = 16u64
const SR_CTRL_OFF_HOOK_CTX: UInt64 = 24u64
const SR_CTRL_OFF_RESOLVE_CTX: UInt64 = 32u64
const SR_CTRL_OFF_GC_PAUSE: UInt64 = 40u64
// Only carriers that could not claim a slot update shared statistics.
const SR_CTRL_OFF_OVERFLOW_ACTIVE_IN_SAFE: UInt64 = 44u64
const SR_CTRL_OFF_HOOK_FLAGS: UInt64 = 48u64
const SR_CTRL_OFF_OVERFLOW_TOTAL_ENTERS: UInt64 = 56u64
const SR_CTRL_OFF_OVERFLOW_TOTAL_LEAVES: UInt64 = 64u64
const SR_CTRL_OFF_TABLE_LOCK: UInt64 = 72u64
const SR_CTRL_OFF_LIVE_COUNT: UInt64 = 80u64
const SR_CTRL_OFF_OVERFLOW_HEAD: UInt64 = 88u64

const SR_HOOK_FLAG_SAFEREGION: UInt32 = 1u32 << 0u32
const SR_HOOK_FLAG_RESOLVE: UInt32 = 1u32 << 1u32

// Per-thread 64-byte slot offsets (at `slot + off`):
const SR_THR_OFF_TID: UInt64 = 0u64
const SR_THR_OFF_IN_SAFE: UInt64 = 8u64
const SR_THR_OFF_DEPTH: UInt64 = 12u64
const SR_THR_OFF_ENTERS: UInt64 = 16u64
// Lifetime counters survive reuse. Retiring a slot advances the common base
// so per-thread observations start at zero without racing a global sum.
const SR_THR_OFF_LEAVES: UInt64 = 48u64
const SR_THR_OFF_BASE: UInt64 = 56u64
const SR_THR_OFF_HANDSHAKE_SAFE_PTR: UInt64 = 24u64
const SR_THR_OFF_HOOK_TOKEN: UInt64 = 32u64
const SR_THR_OFF_HOOK_CTX: UInt64 = 40u64

// ---------------------------------------------------------------------------
// 2. Internal Control Region & Lock-Free Per-Thread Table Lookup
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func syncAddrToHookFnPtr(addr: UInt64): CPointer<SyncSaferegionHookFn> {
    return unsafe { CPointer<SyncSaferegionHookFn>(CPointer<UInt8>() + Int64(addr)) }
}

// Lazily allocates & CAS-publishes the off-heap saferegion control + thread table.
// Every slot's `inSaferegion` is pre-initialized to `SYNC_SAFEREGION_FALSE` BEFORE
// publication so newly claimed slots are immediately consistent for concurrent observers.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncSaferegionCtrlGet(): UInt64 {
    let pool = syncPoolGet()
    if (pool == 0u64) {
        return 0u64
    }
    let slotPtr = syncAddrToU64Ptr(pool + POOL_OFF_SAFEREGION)
    let cur = atomicLoadAcquireU64(slotPtr)
    if (cur != 0u64) {
        return cur
    }
    let mapRes = sysMmap(0u64, SR_REGION_BYTES, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (mapRes.isErr()) {
        return 0u64
    }
    let candidate = mapRes.valU64()
    var i = 0u64
    while (i < SR_MAX_THREADS) {
        let thrSlot = candidate + SR_TABLE_OFFSET + i * SR_THREAD_STRIDE
        rawWriteU32(thrSlot + SR_THR_OFF_IN_SAFE, SYNC_SAFEREGION_FALSE)
        i = i + 1u64
    }
    let prev = atomicCasValU64(slotPtr, 0u64, candidate)
    if (prev == 0u64) {
        return candidate
    }
    let _ = sysMunmap(candidate, SR_REGION_BYTES)
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func syncSaferegionCtrlPeek(): UInt64 {
    let pool = syncPoolGet()
    if (pool == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(syncAddrToU64Ptr(pool + POOL_OFF_SAFEREGION))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func srTableLock(ctrl: UInt64): Unit {
    let lockPtr = syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_TABLE_LOCK)
    while (atomicCasValU32(lockPtr, 0u32, 1u32) != 0u32) {
        cpuPause()
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func srTableUnlock(ctrl: UInt64): Unit {
    atomicStoreReleaseU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_TABLE_LOCK), 0u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func srHashTid(tid: UInt64): UInt64 {
    return ((tid * 0x9E3779B97F4A7C15u64) >> 51u64) & (SR_MAX_THREADS - 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func srIsPrimarySlot(ctrl: UInt64, slot: UInt64): Bool {
    let base = ctrl + SR_TABLE_OFFSET
    return slot >= base && slot < base + SR_MAX_THREADS * SR_THREAD_STRIDE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func srFindThreadSlot(ctrl: UInt64, tid: UInt64): UInt64 {
    if (ctrl == 0u64 || tid == 0u64) {
        return 0u64
    }
    let start = srHashTid(tid)
    var probe = 0u64
    while (probe < SR_MAX_THREADS) {
        let idx = (start + probe) & (SR_MAX_THREADS - 1u64)
        let slot = ctrl + SR_TABLE_OFFSET + idx * SR_THREAD_STRIDE
        let curTid = atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_TID))
        if (curTid == tid) {
            return slot
        }
        if (curTid == 0u64) {
            break
        }
        probe = probe + 1u64
    }
    var ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD))
    while (ovf != 0u64) {
        var i = 0u64
        while (i < SR_OVF_SLOTS) {
            let slot = ovf + SR_OVF_HDR_BYTES + i * SR_THREAD_STRIDE
            if (atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_TID)) == tid) {
                return slot
            }
            i = i + 1u64
        }
        ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ovf))
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func srGetOrClaimThreadSlot(ctrl: UInt64, tid: UInt64): UInt64 {
    if (ctrl == 0u64 || tid == 0u64) {
        return 0u64
    }
    // Lock-free fast path for already-registered threads.
    let fast = srFindThreadSlot(ctrl, tid)
    if (fast != 0u64) {
        return fast
    }
    srTableLock(ctrl)
    let again = srFindThreadSlot(ctrl, tid)
    if (again != 0u64) {
        srTableUnlock(ctrl)
        return again
    }
    // Primary table: reuse first empty or tombstone slot along probe sequence.
    let start = srHashTid(tid)
    var probe = 0u64
    while (probe < SR_MAX_THREADS) {
        let idx = (start + probe) & (SR_MAX_THREADS - 1u64)
        let slot = ctrl + SR_TABLE_OFFSET + idx * SR_THREAD_STRIDE
        let tidPtr = syncAddrToU64Ptr(slot + SR_THR_OFF_TID)
        let curTid = atomicLoadAcquireU64(tidPtr)
        if (curTid == 0u64 || curTid == SR_RETIRED) {
            atomicStoreReleaseU64(tidPtr, tid)
            rawWriteU64(ctrl + SR_CTRL_OFF_LIVE_COUNT, rawReadU64(ctrl + SR_CTRL_OFF_LIVE_COUNT) + 1u64)
            srTableUnlock(ctrl)
            return slot
        }
        probe = probe + 1u64
    }
    // Primary table full (>8192 live carriers): search existing overflow slabs.
    var ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD))
    while (ovf != 0u64) {
        var i = 0u64
        while (i < SR_OVF_SLOTS) {
            let slot = ovf + SR_OVF_HDR_BYTES + i * SR_THREAD_STRIDE
            let tidPtr = syncAddrToU64Ptr(slot + SR_THR_OFF_TID)
            if (atomicLoadAcquireU64(tidPtr) == 0u64) {
                atomicStoreReleaseU64(tidPtr, tid)
                srTableUnlock(ctrl)
                return slot
            }
            i = i + 1u64
        }
        ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ovf))
    }
    // Allocate a new overflow slab so full 64-bit hookToken and nesting depth are preserved.
    let mapRes = sysMmap(0u64, SR_OVF_BYTES, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (mapRes.isErr()) {
        srTableUnlock(ctrl)
        return 0u64
    }
    let slab = mapRes.valU64()
    var i = 0u64
    while (i < SR_OVF_SLOTS) {
        rawWriteU32(slab + SR_OVF_HDR_BYTES + i * SR_THREAD_STRIDE + SR_THR_OFF_IN_SAFE, SYNC_SAFEREGION_FALSE)
        i = i + 1u64
    }
    let prevHead = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD))
    atomicStoreReleaseU64(syncAddrToU64Ptr(slab), prevHead)
    let slot0 = slab + SR_OVF_HDR_BYTES
    atomicStoreReleaseU64(syncAddrToU64Ptr(slot0 + SR_THR_OFF_TID), tid)
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD), slab)
    srTableUnlock(ctrl)
    return slot0
}

// ---------------------------------------------------------------------------
// 3. Public Saferegion Transitions & Dekker STW Pause Gate
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func syncCurrentTid(): UInt64 {
    return schedCarrierId()
}

// Enters GC saferegion for the current OS thread (`Mutator.inline.h:31-42`).
// Returns a non-zero token iff this call performed the outer active -> safe transition
// (nested calls increment nestingDepth and return 0 so the outer caller owns the exit).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncEnterSaferegion(): UInt64 {
    return srEnter(syncCurrentTid())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func srEnter(tid: UInt64): UInt64 {
    let ctrl = syncSaferegionCtrlGet()
    if (ctrl == 0u64) {
        return 0u64
    }
    let slot = srGetOrClaimThreadSlot(ctrl, tid)
    if (slot == 0u64) {
        // Total OOM allocating an overflow slab: fail closed instead of
        // truncating a 64-bit hookToken or breaking nesting/leaveHook pairing.
        cjTrap()
    }
    let depth = atomicLoadAcquireU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH))
    if (depth > 0u32) {
        atomicStoreReleaseU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH), depth + 1u32)
        return 0u64
    }
    // Publish SAFE_REGION_TRUE in SEQ_CST order (`Mutator.h:152`).
    atomicStoreU32(syncAddrToU32Ptr(slot + SR_THR_OFF_IN_SAFE), SYNC_SAFEREGION_TRUE, MEMORY_ORDER_SEQ_CST)
    let hsPtrAddr = atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_HANDSHAKE_SAFE_PTR))
    if (hsPtrAddr != 0u64) {
        atomicStoreReleaseU32(syncAddrToU32Ptr(hsPtrAddr), 1u32)
    }
    // The statistics reader counts positive depths. Make the safe
    // publication visible before counting this carrier as active in safe.
    atomicStoreReleaseU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH), 1u32)
    // Only the owner writes these counters, including at retirement.
    let enters = syncAddrToU64Ptr(slot + SR_THR_OFF_ENTERS)
    atomicStoreReleaseU64(enters, atomicLoadAcquireU64(enters) + 1u64)

    // Invoke optional pluggable `@NoHeapAlloc` enter hook (0 `CJ_MCC_C2NStub`).
    var hookToken = 0u64
    if ((atomicLoadAcquireU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS)) & SR_HOOK_FLAG_SAFEREGION) != 0u32) {
        let enterRaw = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_ENTER_HOOK))
        if (enterRaw != 0u64) {
            let threadCtx = rawReadU64(slot + SR_THR_OFF_HOOK_CTX)
            let ctx = if (threadCtx != 0u64) { threadCtx } else { atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_HOOK_CTX)) }
            hookToken = asmCallFn3(enterRaw, tid, ctx, 0u64)
        }
    }
    rawWriteU64(slot + SR_THR_OFF_HOOK_TOKEN, hookToken)
    if (srIsPrimarySlot(ctrl, slot)) {
        // C2N stubs can preserve just the low byte. Keep it equal to
        // the legacy outer token and put a one-based slot index above it.
        let index = (slot - ctrl - SR_TABLE_OFFSET) / SR_THREAD_STRIDE
        return ((index + 1u64) << 8u64) | 1u64
    }
    return 1u64
}

// Leaves GC saferegion for the current OS thread (`Mutator.h:230-262`, `Mutator.inline.h:44-51`).
// Uses a Dekker SeqCst pair against `gcPauseActive` so a waking thread NEVER escapes
// into managed object accesses while a moving-GC STW pause or relocation is active.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLeaveSaferegion(token: UInt64): Unit {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return
    }
    let index = (token >> 8u64) - 1u64
    var slot = 0u64
    let tid = syncCurrentTid()
    if (index < SR_MAX_THREADS && (token & 255u64) == 1u64) {
        let candidate = ctrl + SR_TABLE_OFFSET + index * SR_THREAD_STRIDE
        // A suspended task can resume on another worker. Never use its
        // original slot unless it still belongs to the current carrier.
        if (atomicLoadAcquireU64(syncAddrToU64Ptr(candidate + SR_THR_OFF_TID)) == tid) {
            slot = candidate
        }
    }
    if (slot == 0u64) { slot = srFindThreadSlot(ctrl, tid) }
    if ((token & 1u64) == 0u64) {
        if (slot != 0u64) {
            let depth = atomicLoadAcquireU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH))
            if (depth > 1u32) {
                atomicStoreReleaseU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH), depth - 1u32)
            }
        }
        return
    }

    if (slot == 0u64) {
        return
    }
    let depthPtr = syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH)
    if (atomicLoadAcquireU32(depthPtr) == 0u32) {
        return
    }

    // Dekker SeqCst exit gate against `gcPauseActive` (`Mutator.h:249-262`).
    let pausePtr = syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE)
    let inSafePtr = syncAddrToU32Ptr(slot + SR_THR_OFF_IN_SAFE)
    let hsPtrAddr = atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_HANDSHAKE_SAFE_PTR))
    while (true) {
        if (hsPtrAddr != 0u64) {
            atomicStoreReleaseU32(syncAddrToU32Ptr(hsPtrAddr), 0u32)
        }
        // MEMORY_ORDER_SEQ_CST lowers to inline xchg on x86_64 (full
        // store-load barrier) and stlr on AArch64 (RCsc-ordered before
        // the subsequent ldar pause load), avoiding a redundant mfence.
        atomicStoreU32(inSafePtr, SYNC_SAFEREGION_FALSE, MEMORY_ORDER_SEQ_CST)
        let pauseVal = atomicLoadU32(pausePtr, MEMORY_ORDER_SEQ_CST)
        if (pauseVal == 0u32) {
            break
        }
        // Active GC STW pause: remain in saferegion and park on futex until GC finishes.
        atomicStoreU32(inSafePtr, SYNC_SAFEREGION_TRUE, MEMORY_ORDER_SEQ_CST)
        if (hsPtrAddr != 0u64) {
            atomicStoreReleaseU32(syncAddrToU32Ptr(hsPtrAddr), 1u32)
        }
        let _ = osAddrWait32(pausePtr, pauseVal, 0u64)
    }
    atomicStoreReleaseU32(depthPtr, 0u32)
    let leaves = syncAddrToU64Ptr(slot + SR_THR_OFF_LEAVES)
    atomicStoreReleaseU64(leaves, atomicLoadAcquireU64(leaves) + 1u64)

    // Invoke optional pluggable `@NoHeapAlloc` leave hook AFTER clearing the STW pause gate.
    if ((atomicLoadAcquireU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS)) & SR_HOOK_FLAG_SAFEREGION) != 0u32) {
        let leaveRaw = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_LEAVE_HOOK))
        if (leaveRaw != 0u64) {
            let hookToken = rawReadU64(slot + SR_THR_OFF_HOOK_TOKEN)
            let threadCtx = rawReadU64(slot + SR_THR_OFF_HOOK_CTX)
            let ctx = if (threadCtx != 0u64) { threadCtx } else { atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_HOOK_CTX)) }
            let _ = asmCallFn3(leaveRaw, hookToken, ctx, 0u64)
        }
    }
}

// ---------------------------------------------------------------------------
// 4. Saferegion Observability, Handshake Binding & GC Pause Coordinator API
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncIsThreadInSaferegion(tid: UInt64): Bool {
    let ctrl = syncSaferegionCtrlPeek()
    let slot = srFindThreadSlot(ctrl, tid)
    if (slot == 0u64) {
        return false
    }
    return atomicLoadU32(syncAddrToU32Ptr(slot + SR_THR_OFF_IN_SAFE), MEMORY_ORDER_SEQ_CST) != SYNC_SAFEREGION_FALSE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncIsCurrentThreadInSaferegion(): Bool {
    return syncIsThreadInSaferegion(syncCurrentTid())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncThreadSaferegionEnters(tid: UInt64): UInt32 {
    let ctrl = syncSaferegionCtrlPeek()
    let slot = srFindThreadSlot(ctrl, tid)
    if (slot == 0u64) {
        return 0u32
    }
    let base = atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_BASE))
    return UInt32(atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_ENTERS)) - base)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncThreadSaferegionLeaves(tid: UInt64): UInt32 {
    let ctrl = syncSaferegionCtrlPeek()
    let slot = srFindThreadSlot(ctrl, tid)
    if (slot == 0u64) {
        return 0u32
    }
    let base = atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_BASE))
    return UInt32(atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_LEAVES)) - base)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncSaferegionActiveCount(): UInt32 {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return 0u32
    }
    var active = atomicLoadU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_ACTIVE_IN_SAFE), MEMORY_ORDER_SEQ_CST)
    var slot = ctrl + SR_TABLE_OFFSET
    while (slot < ctrl + SR_TABLE_OFFSET + SR_MAX_THREADS * SR_THREAD_STRIDE) {
        // Depth stays positive throughout the Dekker pause retry loop.
        if (atomicLoadAcquireU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH)) != 0u32) {
            active = active + 1u32
        }
        slot = slot + SR_THREAD_STRIDE
    }
    var ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD))
    while (ovf != 0u64) {
        var oslot = ovf + SR_OVF_HDR_BYTES
        while (oslot < ovf + SR_OVF_HDR_BYTES + SR_OVF_SLOTS * SR_THREAD_STRIDE) {
            if (atomicLoadAcquireU32(syncAddrToU32Ptr(oslot + SR_THR_OFF_DEPTH)) != 0u32) {
                active = active + 1u32
            }
            oslot = oslot + SR_THREAD_STRIDE
        }
        ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ovf))
    }
    return active
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func srTotal(offset: UInt64, overflow: UInt64): UInt64 {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) { return 0u64 }
    var total = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + overflow))
    var slot = ctrl + SR_TABLE_OFFSET
    while (slot < ctrl + SR_TABLE_OFFSET + SR_MAX_THREADS * SR_THREAD_STRIDE) {
        total = total + atomicLoadAcquireU64(syncAddrToU64Ptr(slot + offset))
        slot = slot + SR_THREAD_STRIDE
    }
    var ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_OVERFLOW_HEAD))
    while (ovf != 0u64) {
        var oslot = ovf + SR_OVF_HDR_BYTES
        while (oslot < ovf + SR_OVF_HDR_BYTES + SR_OVF_SLOTS * SR_THREAD_STRIDE) {
            total = total + atomicLoadAcquireU64(syncAddrToU64Ptr(oslot + offset))
            oslot = oslot + SR_THREAD_STRIDE
        }
        ovf = atomicLoadAcquireU64(syncAddrToU64Ptr(ovf))
    }
    return total
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncSaferegionTotalEnters(): UInt64 {
    return srTotal(SR_THR_OFF_ENTERS, SR_CTRL_OFF_OVERFLOW_TOTAL_ENTERS)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncSaferegionTotalLeaves(): UInt64 {
    return srTotal(SR_THR_OFF_LEAVES, SR_CTRL_OFF_OVERFLOW_TOTAL_LEAVES)
}

// Binds an external `inSafe: Int32` word (e.g., `rt_sched.HandshakeState` + 12) for the
// current thread so `syncEnterSaferegion` / `syncLeaveSaferegion` mirror 1/0 directly
// with zero indirect hook call overhead. Pass 0 to unbind.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncBindThreadHandshakeSafePtr(inSafeAddr: UInt64): Bool {
    let ctrl = syncSaferegionCtrlGet()
    let slot = srGetOrClaimThreadSlot(ctrl, syncCurrentTid())
    if (slot == 0u64) {
        return false
    }
    atomicStoreReleaseU64(syncAddrToU64Ptr(slot + SR_THR_OFF_HANDSHAKE_SAFE_PTR), inSafeAddr)
    return true
}

// Binds an optional per-thread opaque context (e.g. `Mutator*`) passed to saferegion hooks.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncBindThreadHookCtx(ctx: UInt64): Bool {
    let ctrl = syncSaferegionCtrlGet()
    let slot = srGetOrClaimThreadSlot(ctrl, syncCurrentTid())
    if (slot == 0u64) {
        return false
    }
    rawWriteU64(slot + SR_THR_OFF_HOOK_CTX, ctx)
    return true
}

// Begins a global GC STW pause window (supports nesting). Pairs with `syncLeaveSaferegion`
// via `SEQ_CST` fence so no thread parked in saferegion can resume touching managed memory
// until `syncGcPauseEnd()` clears the pause window.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncGcPauseBegin(): UInt32 {
    let ctrl = syncSaferegionCtrlGet()
    if (ctrl == 0u64) {
        return 0u32
    }
    let prev = atomicFetchAddU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), 1u32)
    atomicFenceSeqCst()
    return prev + 1u32
}

// Ends a global GC STW pause window and wakes all threads blocked in `syncLeaveSaferegion`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncGcPauseEnd(): Unit {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return
    }
    let pausePtr = syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE)
    let prev = atomicFetchSubU32(pausePtr, 1u32)
    atomicFenceSeqCst()
    if (prev == 1u32) {
        let _ = osAddrWakeAll32(pausePtr)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncGcPauseIsActive(): Bool {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return false
    }
    return atomicLoadU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), MEMORY_ORDER_SEQ_CST) != 0u32
}

// ---------------------------------------------------------------------------
// 5. Pluggable `@NoHeapAlloc` Saferegion & Moving-GC Reference Resolution Hooks
// ---------------------------------------------------------------------------

// Installs global `@C` `@NoHeapAlloc` saferegion enter/leave hook callbacks.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncSetSaferegionHooks(
    enterFn: SyncSaferegionHookFn,
    leaveFn: SyncSaferegionHookFn,
    ctx: UInt64
): Bool {
    let ctrl = syncSaferegionCtrlGet()
    if (ctrl == 0u64) {
        return false
    }
    let _ = atomicFetchAndU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), !SR_HOOK_FLAG_SAFEREGION)
    atomicFenceSeqCst()
    unsafe {
        syncAddrToHookFnPtr(ctrl + SR_CTRL_OFF_ENTER_HOOK).write(enterFn)
        syncAddrToHookFnPtr(ctrl + SR_CTRL_OFF_LEAVE_HOOK).write(leaveFn)
    }
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_HOOK_CTX), ctx)
    let _ = atomicFetchOrU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), SR_HOOK_FLAG_SAFEREGION)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncClearSaferegionHooks(): Unit {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return
    }
    let _ = atomicFetchAndU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), !SR_HOOK_FLAG_SAFEREGION)
    atomicFenceSeqCst()
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_ENTER_HOOK), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_LEAVE_HOOK), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_HOOK_CTX), 0u64)
}

// Installs an optional moving-GC reference resolution / load-barrier hook
// `resolveFn(handleSlotAddr, ctx) -> currentUncoloredObjAddr` (for ZGC colored-pointer
// load barriers / `WeakHandle::resolve`, `Sync.cpp:399,614,877,916`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncSetRefResolveHook(resolveFn: SyncSaferegionHookFn, ctx: UInt64): Bool {
    let ctrl = syncSaferegionCtrlGet()
    if (ctrl == 0u64) {
        return false
    }
    let _ = atomicFetchAndU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), !SR_HOOK_FLAG_RESOLVE)
    atomicFenceSeqCst()
    unsafe {
        syncAddrToHookFnPtr(ctrl + SR_CTRL_OFF_RESOLVE_HOOK).write(resolveFn)
    }
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_RESOLVE_CTX), ctx)
    let _ = atomicFetchOrU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), SR_HOOK_FLAG_RESOLVE)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncClearRefResolveHook(): Unit {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) {
        return
    }
    let _ = atomicFetchAndU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS), !SR_HOOK_FLAG_RESOLVE)
    atomicFenceSeqCst()
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_RESOLVE_HOOK), 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_RESOLVE_CTX), 0u64)
}

// Resolves a GC-tracked root/handle slot (or managed ref field slot) into the current
// live managed object address. Invokes the registered load-barrier/resolve hook when
// installed, or reads `*handleSlotAddr` with Acquire ordering otherwise.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncResolveObjHandle(handleSlotAddr: UInt64): UInt64 {
    if (handleSlotAddr == 0u64) {
        return 0u64
    }
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl != 0u64 &&
        (atomicLoadAcquireU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_HOOK_FLAGS)) & SR_HOOK_FLAG_RESOLVE) != 0u32) {
        let resolveRaw = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_RESOLVE_HOOK))
        if (resolveRaw != 0u64) {
            let ctx = atomicLoadAcquireU64(syncAddrToU64Ptr(ctrl + SR_CTRL_OFF_RESOLVE_CTX))
            return asmCallFn3(resolveRaw, handleSlotAddr, ctx, 0u64)
        }
    }
    return atomicLoadAcquireU64(syncAddrToU64Ptr(handleSlotAddr))
}

// Reclaim trailing tombstones under SR_CTRL_OFF_TABLE_LOCK so probe chains
// stay intact for lock-free readers while preventing permanent tombstone decay.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncReleaseCarrier(): Unit {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl == 0u64) { return }
    srTableLock(ctrl)
    let slot = srFindThreadSlot(ctrl, syncCurrentTid())
    if (slot == 0u64) {
        srTableUnlock(ctrl)
        return
    }
    // A foreign thread may exit while still in native code. Balance its
    // outer entry without invoking a resume hook on a retired mutator.
    if (atomicLoadAcquireU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH)) != 0u32) {
        atomicStoreReleaseU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH), 0u32)
        atomicStoreReleaseU32(syncAddrToU32Ptr(slot + SR_THR_OFF_IN_SAFE), SYNC_SAFEREGION_FALSE)
        atomicStoreReleaseU64(syncAddrToU64Ptr(slot + SR_THR_OFF_LEAVES),
            atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_ENTERS)))
    }
    rawWriteU64(slot + SR_THR_OFF_HOOK_TOKEN, 0u64)
    rawWriteU64(slot + SR_THR_OFF_HOOK_CTX, 0u64)
    rawWriteU64(slot + SR_THR_OFF_HANDSHAKE_SAFE_PTR, 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(slot + SR_THR_OFF_BASE),
        atomicLoadAcquireU64(syncAddrToU64Ptr(slot + SR_THR_OFF_ENTERS)))
    if (srIsPrimarySlot(ctrl, slot)) {
        let mask = SR_MAX_THREADS - 1u64
        let idx = (slot - ctrl - SR_TABLE_OFFSET) / SR_THREAD_STRIDE
        atomicStoreReleaseU64(syncAddrToU64Ptr(slot + SR_THR_OFF_TID), SR_RETIRED)
        let live = rawReadU64(ctrl + SR_CTRL_OFF_LIVE_COUNT)
        let nextLive = if (live > 0u64) { live - 1u64 } else { 0u64 }
        rawWriteU64(ctrl + SR_CTRL_OFF_LIVE_COUNT, nextLive)
        if (nextLive == 0u64) {
            // No active entries remain in primary table: clear all tombstones cleanly.
            var j = 0u64
            while (j < SR_MAX_THREADS) {
                let s = ctrl + SR_TABLE_OFFSET + j * SR_THREAD_STRIDE
                let p = syncAddrToU64Ptr(s + SR_THR_OFF_TID)
                if (atomicLoadAcquireU64(p) == SR_RETIRED) {
                    atomicStoreReleaseU64(p, 0u64)
                }
                j = j + 1u64
            }
        } else {
            // If the next slot is empty, no probe chain depends on this slot or any
            // contiguous preceding tombstones; collapse them back to empty (0).
            let nextIdx = (idx + 1u64) & mask
            let nextSlot = ctrl + SR_TABLE_OFFSET + nextIdx * SR_THREAD_STRIDE
            if (atomicLoadAcquireU64(syncAddrToU64Ptr(nextSlot + SR_THR_OFF_TID)) == 0u64) {
                var cur = idx
                var steps = 0u64
                while (steps < SR_MAX_THREADS) {
                    let curSlot = ctrl + SR_TABLE_OFFSET + cur * SR_THREAD_STRIDE
                    let curPtr = syncAddrToU64Ptr(curSlot + SR_THR_OFF_TID)
                    if (atomicLoadAcquireU64(curPtr) != SR_RETIRED) { break }
                    atomicStoreReleaseU64(curPtr, 0u64)
                    cur = (cur - 1u64) & mask
                    steps = steps + 1u64
                }
            }
        }
    } else {
        // Overflow slab slots are scanned linearly; clear directly to 0.
        atomicStoreReleaseU64(syncAddrToU64Ptr(slot + SR_THR_OFF_TID), 0u64)
    }
    srTableUnlock(ctrl)
}

// C2N callers may already be in nested safe regions. Leave the old OS
// worker active before saving SP, then rebuild nesting on the new worker.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncSuspendSafe(): UInt64 {
    let ctrl = syncSaferegionCtrlPeek()
    let slot = srFindThreadSlot(ctrl, syncCurrentTid())
    if (slot == 0u64) { return 0u64 }
    let depth = atomicLoadAcquireU32(syncAddrToU32Ptr(slot + SR_THR_OFF_DEPTH))
    // The active worker must cover the interval between saving SP and
    // publishing PENDING. Pass the slot-indexed token so leave stays O(1).
    if (depth != 0u32) {
        if (srIsPrimarySlot(ctrl, slot)) {
            let index = (slot - ctrl - SR_TABLE_OFFSET) / SR_THREAD_STRIDE
            syncLeaveSaferegion(((index + 1u64) << 8u64) | 1u64)
        } else {
            syncLeaveSaferegion(1u64)
        }
    }
    return UInt64(depth)
}
