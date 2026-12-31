// Zero-Cost-When-Off Lock-Order Cycle Detector (`CJCJ_RT_LOCKDEP=1|strict`).
//
// Inspired by Blood `std/rt/lockdep.blood`:
// - Default (`g_lockdepMode == 0`): fast path is a single relaxed atomic load
//   (`syncLockdepEnabled()`) with zero heap/mmap allocation and zero lock overhead.
// - Enabled (`CJCJ_RT_LOCKDEP=1` warn mode, or `CJCJ_RT_LOCKDEP=strict` trap mode):
//   lazily commits one off-heap anonymous region (`vmemCommitAnon`) tracking:
//     1. Per-thread held-lock stacks (up to `LD_MAX_THREADS` x `LD_MAX_DEPTH`).
//     2. Directed lock-order dependency DAG (`LD_MAX_LOCKS` x `LD_MAX_LOCKS` bitmatrix).
//   Before blocking (or on uncontended acquire) of lock `T` while holding `{H_1, ..., H_k}`,
//   runs reachability from `T` against the held-set bitmask. If `T ->* H_i` exists,
//   an AB-BA (or transitive A->B->...->A) lock-order inversion is detected before
//   deadlocking: records the violation witness, writes a diagnostic line to stderr,
//   and traps via `cjTrap()` in `strict` mode (keeping the recorded graph acyclic).
//
// Nodes are keyed by the mutex's off-heap wait node, not by the mutex address: the
// collector may move a held mutex, and a new mutex may reuse a dead one's address.
// `syncLockdepRetire` forgets a lock when its wait node is freed.
//
// 100% `--freestanding`, `@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrierRec`, zero libc.

package rt_sync

import rt_asm.cjTrap
import rt_mem.{
    cpuPause,
    atomicLoadU32,
    atomicStoreReleaseU32,
    atomicCasBoolU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicFetchAddU64,
    rawReadU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    MEMORY_ORDER_RELAXED
}
import rt_sys.{vmemCommitAnon, sysWrite}

public const LOCKDEP_MODE_OFF: UInt32 = 0u32
public const LOCKDEP_MODE_WARN: UInt32 = 1u32
public const LOCKDEP_MODE_STRICT: UInt32 = 2u32

const LD_MAX_LOCKS: UInt64 = 1024u64
const LD_ROW_WORDS: UInt64 = 16u64       // 1024 / 64
const LD_ROW_BYTES: UInt64 = 128u64      // 16 * 8
const LD_MAX_THREADS: UInt64 = 256u64
const LD_MAX_DEPTH: UInt64 = 32u64
const LD_THR_STRIDE: UInt64 = 160u64     // tid@0, depth@8, stack[32]@16..144
const LD_NODE_NONE: UInt32 = 0xFFFF_FFFFu32

const LD_OFF_NODE_COUNT: UInt64 = 0u64
const LD_OFF_EDGE_COUNT: UInt64 = 8u64
const LD_OFF_VIOLATIONS: UInt64 = 16u64
const LD_OFF_LAST_FROM: UInt64 = 24u64
const LD_OFF_LAST_TO: UInt64 = 32u64
const LD_OFF_LAST_TID: UInt64 = 40u64
const LD_OFF_OVERFLOWS: UInt64 = 48u64

const LD_OFF_NODES: UInt64 = 256u64
const LD_OFF_ADJ: UInt64 = 8448u64           // 256 + 1024 * 8
const LD_OFF_THREADS: UInt64 = 139520u64     // 8448 + 1024 * 128
const LD_OFF_VISITED: UInt64 = 180480u64     // 139520 + 256 * 160
const LD_OFF_HELD_MASK: UInt64 = 180608u64   // 180480 + 128
const LD_OFF_QUEUE: UInt64 = 180736u64       // 180608 + 128
const LD_OFF_ADDRS: UInt64 = 188416u64       // last seen mutex address per node, for reports
const LD_STATE_BYTES: UInt64 = 196608u64     // 48 * 4096

// Literal-initialized freestanding globals (zero bytes committed when OFF).
var g_lockdepMode: UInt32 = 0u32
var g_lockdepLock: UInt32 = 0u32
var g_lockdepState: UInt64 = 0u64
var g_lockdepAllocCount: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func syncLockdepEnabled(): Bool {
    return atomicLoadU32(unsafe { CPointer<UInt32>(inout g_lockdepMode) }, MEMORY_ORDER_RELAXED) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepGetMode(): UInt32 {
    return atomicLoadU32(unsafe { CPointer<UInt32>(inout g_lockdepMode) }, MEMORY_ORDER_RELAXED)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepSetMode(mode: UInt32): Unit {
    let clamped = if (mode > LOCKDEP_MODE_STRICT) { LOCKDEP_MODE_STRICT } else { mode }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_lockdepMode) }, clamped)
}

// Parses `CJCJ_RT_LOCKDEP` value (`"1"`, `"warn"`, `"strict"`, `"2"`, `"0"`, `"off"`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepInitFromEnvStr(valPtr: UInt64): UInt32 {
    if (valPtr == 0u64) {
        syncLockdepSetMode(LOCKDEP_MODE_OFF)
        return LOCKDEP_MODE_OFF
    }
    let b0 = rawReadU8(valPtr)
    if (b0 == 0u8 || b0 == 48u8) { // "" or '0'
        syncLockdepSetMode(LOCKDEP_MODE_OFF)
        return LOCKDEP_MODE_OFF
    }
    var mode = LOCKDEP_MODE_OFF
    if (b0 == 49u8 && rawReadU8(valPtr + 1u64) == 0u8) { // "1"
        mode = LOCKDEP_MODE_WARN
    } else if (b0 == 50u8 && rawReadU8(valPtr + 1u64) == 0u8) { // "2"
        mode = LOCKDEP_MODE_STRICT
    } else if ((b0 == 115u8 || b0 == 83u8) && // 's'/'S' ("strict")
        (rawReadU8(valPtr + 1u64) == 116u8 || rawReadU8(valPtr + 1u64) == 84u8) &&
        (rawReadU8(valPtr + 2u64) == 114u8 || rawReadU8(valPtr + 2u64) == 82u8) &&
        (rawReadU8(valPtr + 3u64) == 105u8 || rawReadU8(valPtr + 3u64) == 73u8) &&
        (rawReadU8(valPtr + 4u64) == 99u8 || rawReadU8(valPtr + 4u64) == 67u8) &&
        (rawReadU8(valPtr + 5u64) == 116u8 || rawReadU8(valPtr + 5u64) == 84u8) &&
        rawReadU8(valPtr + 6u64) == 0u8) {
        mode = LOCKDEP_MODE_STRICT
    } else if ((b0 == 119u8 || b0 == 87u8) && // 'w'/'W' ("warn")
        (rawReadU8(valPtr + 1u64) == 97u8 || rawReadU8(valPtr + 1u64) == 65u8) &&
        (rawReadU8(valPtr + 2u64) == 114u8 || rawReadU8(valPtr + 2u64) == 82u8) &&
        (rawReadU8(valPtr + 3u64) == 110u8 || rawReadU8(valPtr + 3u64) == 78u8) &&
        rawReadU8(valPtr + 4u64) == 0u8) {
        mode = LOCKDEP_MODE_WARN
    }
    syncLockdepSetMode(mode)
    return mode
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepSpinLock(): Unit {
    let lp = unsafe { CPointer<UInt32>(inout g_lockdepLock) }
    while (!atomicCasBoolU32(lp, 0u32, 1u32)) {
        cpuPause()
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepSpinUnlock(): Unit {
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_lockdepLock) }, 0u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepEnsureState(): UInt64 {
    let sp = unsafe { CPointer<UInt64>(inout g_lockdepState) }
    var st = atomicLoadAcquireU64(sp)
    if (st != 0u64) { return st }
    st = vmemCommitAnon(LD_STATE_BYTES)
    if (st == 0u64) { return 0u64 }
    atomicStoreReleaseU64(sp, st)
    let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_lockdepAllocCount) }, 1u64)
    return st
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepReset(): Unit {
    lockdepSpinLock()
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st != 0u64) {
        rawMemZero(st, LD_STATE_BYTES)
    }
    lockdepSpinUnlock()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepViolationCount(): UInt64 {
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st == 0u64) { return 0u64 }
    return rawReadU64(st + LD_OFF_VIOLATIONS)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepLastViolationFrom(): UInt64 {
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st == 0u64) { return 0u64 }
    return rawReadU64(st + LD_OFF_LAST_FROM)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepLastViolationTo(): UInt64 {
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st == 0u64) { return 0u64 }
    return rawReadU64(st + LD_OFF_LAST_TO)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepEdgeCount(): UInt64 {
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st == 0u64) { return 0u64 }
    return rawReadU64(st + LD_OFF_EDGE_COUNT)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepTableAllocCount(): UInt64 {
    return atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepAllocCount) })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncLockdepHeldDepth(tid: UInt64): UInt32 {
    if (tid == 0u64) { return 0u32 }
    lockdepSpinLock()
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    var depth = 0u32
    if (st != 0u64) {
        let slot = lockdepFindThreadSlot(st, tid, false)
        if (slot != 0u64) { depth = rawReadU32(slot + 8u64) }
    }
    lockdepSpinUnlock()
    return depth
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepGetOrAllocNode(st: UInt64, lockId: UInt64, lockAddr: UInt64): UInt32 {
    if (lockId == 0u64) { return LD_NODE_NONE }
    let count = UInt64(rawReadU32(st + LD_OFF_NODE_COUNT))
    var free = count
    var i = 0u64
    while (i < count) {
        let key = rawReadU64(st + LD_OFF_NODES + i * 8u64)
        if (key == lockId) {
            rawWriteU64(st + LD_OFF_ADDRS + i * 8u64, lockAddr)
            return UInt32(i)
        }
        if (key == 0u64 && free == count) { free = i }
        i += 1u64
    }
    // BOUNDED_CACHE_OK: diagnostic lockdep table caps distinct tracked locks and counts overflow.
    if (free >= LD_MAX_LOCKS) {
        rawWriteU64(st + LD_OFF_OVERFLOWS, rawReadU64(st + LD_OFF_OVERFLOWS) + 1u64)
        return LD_NODE_NONE
    }
    rawWriteU64(st + LD_OFF_NODES + free * 8u64, lockId)
    rawWriteU64(st + LD_OFF_ADDRS + free * 8u64, lockAddr)
    if (free == count) { rawWriteU32(st + LD_OFF_NODE_COUNT, UInt32(count + 1u64)) }
    return UInt32(free)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepFindNode(st: UInt64, lockId: UInt64): UInt32 {
    let count = UInt64(rawReadU32(st + LD_OFF_NODE_COUNT))
    var i = 0u64
    while (i < count) {
        if (rawReadU64(st + LD_OFF_NODES + i * 8u64) == lockId) { return UInt32(i) }
        i += 1u64
    }
    return LD_NODE_NONE
}

// Drops the innermost entry of `nodeId` from a held stack. An empty stack frees its slot.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepStackRemove(slot: UInt64, nodeId: UInt32): Unit {
    let depth = rawReadU32(slot + 8u64)
    var idx = Int64(depth) - 1
    while (idx >= 0) {
        if (rawReadU32(slot + 16u64 + UInt64(idx) * 4u64) == nodeId) {
            var shift = UInt64(idx)
            let last = UInt64(depth) - 1u64
            while (shift < last) {
                rawWriteU32(slot + 16u64 + shift * 4u64, rawReadU32(slot + 16u64 + (shift + 1u64) * 4u64))
                shift += 1u64
            }
            rawWriteU32(slot + 8u64, depth - 1u32)
            if (depth == 1u32) { rawWriteU64(slot, 0u64) }
            return
        }
        idx -= 1
    }
}

// Forgets a dead lock: its node, every edge to or from it, and any stale held entry.
// Must run before the memory behind `lockId` can be handed to another mutex.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepRetire(lockId: UInt64): Unit {
    let sp = unsafe { CPointer<UInt64>(inout g_lockdepState) }
    if (lockId == 0u64 || atomicLoadAcquireU64(sp) == 0u64) { return }
    lockdepSpinLock()
    let st = atomicLoadAcquireU64(sp)
    let nodeId = lockdepFindNode(st, lockId)
    if (nodeId != LD_NODE_NONE) {
        let id = UInt64(nodeId)
        rawWriteU64(st + LD_OFF_NODES + id * 8u64, 0u64)
        rawWriteU64(st + LD_OFF_ADDRS + id * 8u64, 0u64)
        rawMemZero(st + LD_OFF_ADJ + id * LD_ROW_BYTES, LD_ROW_BYTES)
        let keep = !(1u64 << (id & 63u64))
        let count = UInt64(rawReadU32(st + LD_OFF_NODE_COUNT))
        var i = 0u64
        while (i < count) {
            let word = st + LD_OFF_ADJ + i * LD_ROW_BYTES + (id >> 6u64) * 8u64
            rawWriteU64(word, rawReadU64(word) & keep)
            i += 1u64
        }
        i = 0u64
        while (i < LD_MAX_THREADS) {
            let slot = st + LD_OFF_THREADS + i * LD_THR_STRIDE
            if (rawReadU64(slot) != 0u64) { lockdepStackRemove(slot, nodeId) }
            i += 1u64
        }
    }
    lockdepSpinUnlock()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepFindThreadSlot(st: UInt64, tid: UInt64, create: Bool): UInt64 {
    var firstFree = 0u64
    var i = 0u64
    while (i < LD_MAX_THREADS) {
        let slot = st + LD_OFF_THREADS + i * LD_THR_STRIDE
        let cur = rawReadU64(slot)
        if (cur == tid) { return slot }
        if (cur == 0u64 && firstFree == 0u64) { firstFree = slot }
        i += 1u64
    }
    if (!create || firstFree == 0u64) {
        if (create) {
            rawWriteU64(st + LD_OFF_OVERFLOWS, rawReadU64(st + LD_OFF_OVERFLOWS) + 1u64)
        }
        return 0u64
    }
    rawWriteU64(firstFree, tid)
    rawWriteU32(firstFree + 8u64, 0u32)
    return firstFree
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepStackContains(slot: UInt64, depth: UInt32, nodeId: UInt32): Bool {
    var i = 0u64
    let n = UInt64(depth)
    while (i < n) {
        if (rawReadU32(slot + 16u64 + i * 4u64) == nodeId) { return true }
        i += 1u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepStackPush(st: UInt64, slot: UInt64, nodeId: UInt32): Unit {
    let depth = rawReadU32(slot + 8u64)
    if (lockdepStackContains(slot, depth, nodeId)) { return }
    // BOUNDED_CACHE_OK: diagnostic lock stack caps nesting depth and records overflow.
    if (UInt64(depth) >= LD_MAX_DEPTH) {
        rawWriteU64(st + LD_OFF_OVERFLOWS, rawReadU64(st + LD_OFF_OVERFLOWS) + 1u64)
        return
    }
    rawWriteU32(slot + 16u64 + UInt64(depth) * 4u64, nodeId)
    rawWriteU32(slot + 8u64, depth + 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepAdjAdd(st: UInt64, fromId: UInt32, toId: UInt32): Unit {
    if (fromId == toId) { return }
    let wordAddr = st + LD_OFF_ADJ + UInt64(fromId) * LD_ROW_BYTES + (UInt64(toId) >> 6u64) * 8u64
    let bit = 1u64 << (UInt64(toId) & 63u64)
    let prev = rawReadU64(wordAddr)
    if ((prev & bit) == 0u64) {
        rawWriteU64(wordAddr, prev | bit)
        rawWriteU64(st + LD_OFF_EDGE_COUNT, rawReadU64(st + LD_OFF_EDGE_COUNT) + 1u64)
    }
}

// Checks whether `startId` can reach any lock marked in `LD_OFF_HELD_MASK`.
// Returns the first reachable held lock nodeId, or `LD_NODE_NONE` if acyclic.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepFindReachableHeld(st: UInt64, startId: UInt32): UInt32 {
    let rowBase = st + LD_OFF_ADJ + UInt64(startId) * LD_ROW_BYTES
    // Fast O(1) direct 2-lock AB-BA check across the 16-word bitmask.
    var w = 0u64
    while (w < LD_ROW_WORDS) {
        let hit = rawReadU64(rowBase + w * 8u64) & rawReadU64(st + LD_OFF_HELD_MASK + w * 8u64)
        if (hit != 0u64) {
            var bit = 0u64
            while (bit < 64u64) {
                if (((hit >> bit) & 1u64) != 0u64) { return UInt32(w * 64u64 + bit) }
                bit += 1u64
            }
        }
        w += 1u64
    }
    // Full transitive BFS for 3+ lock cycles (A -> B -> C -> A).
    rawMemZero(st + LD_OFF_VISITED, LD_ROW_BYTES)
    rawWriteU64(
        st + LD_OFF_VISITED + (UInt64(startId) >> 6u64) * 8u64,
        1u64 << (UInt64(startId) & 63u64)
    )
    rawWriteU32(st + LD_OFF_QUEUE, startId)
    var qHead = 0u64
    var qTail = 1u64
    while (qHead < qTail) {
        let cur = rawReadU32(st + LD_OFF_QUEUE + qHead * 4u64)
        qHead += 1u64
        let curRow = st + LD_OFF_ADJ + UInt64(cur) * LD_ROW_BYTES
        w = 0u64
        while (w < LD_ROW_WORDS) {
            let edges = rawReadU64(curRow + w * 8u64)
            if (edges != 0u64) {
                let hit = edges & rawReadU64(st + LD_OFF_HELD_MASK + w * 8u64)
                if (hit != 0u64) {
                    var bit = 0u64
                    while (bit < 64u64) {
                        if (((hit >> bit) & 1u64) != 0u64) { return UInt32(w * 64u64 + bit) }
                        bit += 1u64
                    }
                }
                let visAddr = st + LD_OFF_VISITED + w * 8u64
                let vis = rawReadU64(visAddr)
                let fresh = edges & !vis
                if (fresh != 0u64) {
                    rawWriteU64(visAddr, vis | fresh)
                    var bit = 0u64
                    while (bit < 64u64) {
                        if (((fresh >> bit) & 1u64) != 0u64) {
                            if (qTail < LD_MAX_LOCKS) {
                                rawWriteU32(st + LD_OFF_QUEUE + qTail * 4u64, UInt32(w * 64u64 + bit))
                                qTail += 1u64
                            }
                        }
                        bit += 1u64
                    }
                }
            }
            w += 1u64
        }
    }
    return LD_NODE_NONE
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepEmitWarning(): Unit {
    // "[CJCJ_RT_LOCKDEP] lock-order inversion detected\n"
    var msg: VArray<UInt8, $48> = [
        91, 67, 74, 67, 74, 95, 82, 84, 95, 76, 79, 67, 75, 68, 69, 80, 93, 32,
        108, 111, 99, 107, 45, 111, 114, 100, 101, 114, 32,
        105, 110, 118, 101, 114, 115, 105, 111, 110, 32,
        100, 101, 116, 101, 99, 116, 101, 100, 10
    ]
    let _ = unsafe { sysWrite(2i32, CPointer<UInt8>(inout msg), 48u64) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepCheckLocked(st: UInt64, slot: UInt64, tid: UInt64, targetId: UInt32, targetAddr: UInt64): Bool {
    let depth = rawReadU32(slot + 8u64)
    if (depth == 0u32 || lockdepStackContains(slot, depth, targetId)) {
        return false
    }
    rawMemZero(st + LD_OFF_HELD_MASK, LD_ROW_BYTES)
    var i = 0u64
    let n = UInt64(depth)
    while (i < n) {
        let heldId = UInt64(rawReadU32(slot + 16u64 + i * 4u64))
        let wordAddr = st + LD_OFF_HELD_MASK + (heldId >> 6u64) * 8u64
        rawWriteU64(wordAddr, rawReadU64(wordAddr) | (1u64 << (heldId & 63u64)))
        i += 1u64
    }
    let cycleHit = lockdepFindReachableHeld(st, targetId)
    if (cycleHit != LD_NODE_NONE) {
        let fromAddr = rawReadU64(st + LD_OFF_ADDRS + UInt64(cycleHit) * 8u64)
        rawWriteU64(st + LD_OFF_VIOLATIONS, rawReadU64(st + LD_OFF_VIOLATIONS) + 1u64)
        rawWriteU64(st + LD_OFF_LAST_FROM, fromAddr)
        rawWriteU64(st + LD_OFF_LAST_TO, targetAddr)
        rawWriteU64(st + LD_OFF_LAST_TID, tid)
        return true
    }
    // Graph stays acyclic: record edges `held -> target` for all currently held locks.
    i = 0u64
    while (i < n) {
        let heldId = rawReadU32(slot + 16u64 + i * 4u64)
        lockdepAdjAdd(st, heldId, targetId)
        i += 1u64
    }
    return false
}

// Fast combined check + push for uncontended blocking lock acquisition.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepCheckAndAcquire(tid: UInt64, lockId: UInt64, lockAddr: UInt64): Unit {
    let mode = syncLockdepGetMode()
    if (mode == LOCKDEP_MODE_OFF || tid == 0u64 || lockId == 0u64) { return }
    lockdepSpinLock()
    let st = lockdepEnsureState()
    var violated = false
    if (st != 0u64) {
        let nodeId = lockdepGetOrAllocNode(st, lockId, lockAddr)
        let slot = lockdepFindThreadSlot(st, tid, true)
        if (nodeId != LD_NODE_NONE && slot != 0u64) {
            violated = lockdepCheckLocked(st, slot, tid, nodeId, lockAddr)
            lockdepStackPush(st, slot, nodeId)
        }
    }
    lockdepSpinUnlock()
    if (violated) {
        lockdepEmitWarning()
        if (mode == LOCKDEP_MODE_STRICT) { cjTrap() }
    }
}

// Contended blocking path: check order BEFORE blocking so live AB-BA deadlocks
// are caught immediately instead of hanging.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepBeforeLock(tid: UInt64, lockId: UInt64, lockAddr: UInt64): Unit {
    let mode = syncLockdepGetMode()
    if (mode == LOCKDEP_MODE_OFF || tid == 0u64 || lockId == 0u64) { return }
    lockdepSpinLock()
    let st = lockdepEnsureState()
    var violated = false
    if (st != 0u64) {
        let nodeId = lockdepGetOrAllocNode(st, lockId, lockAddr)
        let slot = lockdepFindThreadSlot(st, tid, false)
        if (nodeId != LD_NODE_NONE && slot != 0u64) {
            violated = lockdepCheckLocked(st, slot, tid, nodeId, lockAddr)
        }
    }
    lockdepSpinUnlock()
    if (violated) {
        lockdepEmitWarning()
        if (mode == LOCKDEP_MODE_STRICT) { cjTrap() }
    }
}

// Push onto the thread's held stack after a contended acquire or tryLock succeeds.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepAfterAcquire(tid: UInt64, lockId: UInt64, lockAddr: UInt64): Unit {
    if (!syncLockdepEnabled() || tid == 0u64 || lockId == 0u64) { return }
    lockdepSpinLock()
    let st = lockdepEnsureState()
    if (st != 0u64) {
        let nodeId = lockdepGetOrAllocNode(st, lockId, lockAddr)
        let slot = lockdepFindThreadSlot(st, tid, true)
        if (nodeId != LD_NODE_NONE && slot != 0u64) {
            lockdepStackPush(st, slot, nodeId)
        }
    }
    lockdepSpinUnlock()
}

// Removes `lockId` from `tid`'s held stack on final release (supports hand-over-hand unlock).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepOnRelease(tid: UInt64, lockId: UInt64): Unit {
    if (!syncLockdepEnabled() || tid == 0u64 || lockId == 0u64) { return }
    lockdepSpinLock()
    let st = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_lockdepState) })
    if (st != 0u64) {
        let slot = lockdepFindThreadSlot(st, tid, false)
        if (slot != 0u64) {
            let nodeId = lockdepFindNode(st, lockId)
            if (nodeId != LD_NODE_NONE) { lockdepStackRemove(slot, nodeId) }
        }
    }
    lockdepSpinUnlock()
}
