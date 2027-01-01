// rt_zgc_cycle - Pure-Cangjie Local Region Allocator (`LocalObjectAllocator` +
// `MCC_{Start,End}LocalRegion`, `MCC_NewLocal*`, `MCC_{Add,Remove}LocalFinalizer`,
// `CJ_MCC_MaybeLocalWrite*`, `CJ_MCC_AssignLocalGeneric`, `CJ_MCC_GetAllocatedLocalObjectSize`).
//
// Cangjie Runtime anchors:
//   - wt_008_int_rt/runtime/src/Heap/Allocator/LocalObjectAllocator.h
//   - wt_008_int_rt/runtime/src/Heap/Allocator/LocalObjectAllocator.cpp
//   - wt_008_int_rt/runtime/src/CompilerCalls.cpp:2741-2835, 3247-3383
//
// Zero libc malloc, zero C++ STL (`std::vector`, `std::mutex`), zero managed heap allocs.

package rt_zgc_cycle

import rt_asm.cjTrap
import rt_sys.{vmemCommitAnon, vmemRelease, sysCarrierTid}
import rt_sched.schedLiveCJThreadGetHandle
import rt_mem.{
    SpinLock, spinLockInit, spinLockAcquire, spinLockRelease,
    atomicFetchSubU64, atomicCasValU64, rawMemCopy, rawMemMove
}
import rt_obj.{
    initObjectHeaderRelease, GCTibSlotStream,
    OBJECT_HEADER_SIZE, TI64_INSTANCE_SIZE_OFFSET,
    TI64_GCTIB_OFFSET, TYPE_KIND_RAWARRAY
}
import rt_zgc.{zU64ToU64Ptr, zU64ToBytePtr, zGlobalsIsHeapAddress}

const ZLOC_DEFAULT_BUDGET: UInt64 = 256u64 * 1024u64 * 1024u64 // 256 MiB
const ZLOC_DEFAULT_CHUNK_SIZE: UInt64 = 4096u64
const ZLOC_MAX_THREADS: UInt64 = 65536u64
// Owner of an entry whose task closed its last region. The pools stay mapped.
const ZLOC_IDLE_OWNER: UInt64 = 0xffff_ffff_ffff_fffeu64
const ZLOC_INIT_FRAMES_PER_THREAD: UInt64 = 128u64
const ZLOC_INIT_FIN_NODES: UInt64 = 4096u64
const ZLOC_MAX_ROOT_NODES: UInt64 = 8192u64
const ZLOC_ROOT_DEDUP_WINDOW: UInt64 = 16u64

// Shared local allocator control block offsets:
const ZLS_LOCK: UInt64 = 0u64           // SpinLock
const ZLS_BUDGET_LIMIT: UInt64 = 64u64
const ZLS_BUDGET_USED: UInt64 = 72u64
const ZLS_ALLOC_BYTES: UInt64 = 80u64   // exact allocated bytes across active local regions
const ZLS_THREAD_TABLE: UInt64 = 128u64 // ZLOC_MAX_THREADS x ZLT_SIZE

// Per-thread LocalMutatorData (64 bytes):
//   +0  owner (UInt64): task handle, or OS thread ID outside any task
//   +8  headChunk (UInt64)
//   +16 currentChunk (UInt64)
//   +24 framePool (UInt64) -> points to { cap @+0, overflowDepth @+8, frames[cap] @+16 }
//   +32 frameDepth (UInt64)
//   +40 finalizerPool (UInt64) -> points to { cap @+0, reserved @+8, entries[cap] @+16 }
//   +48 finalizerCount (UInt64)
//   +56 rootPool (UInt64) -> points to { count @+0, cap @+8, entries[cap] @+16 }
const ZLT_SIZE: UInt64 = 64u64
const ZLOC_STATE_BYTES: UInt64 = (ZLS_THREAD_TABLE + ZLOC_MAX_THREADS * ZLT_SIZE + 4095u64) & (!4095u64)
const ZLT_TID: UInt64 = 0u64
const ZLT_HEAD_CHUNK: UInt64 = 8u64
const ZLT_CUR_CHUNK: UInt64 = 16u64
const ZLT_FRAMES: UInt64 = 24u64
const ZLT_FRAME_DEPTH: UInt64 = 32u64
const ZLT_FIN_POOL: UInt64 = 40u64
const ZLT_FIN_COUNT: UInt64 = 48u64
const ZLT_ROOT_POOL: UInt64 = 56u64

// LocalChunk header (64 bytes at start of each mmap'd chunk):
//   +0  prev (UInt64)
//   +8  next (UInt64)
//   +16 base (UInt64)       // chunk + 64
//   +24 top (UInt64)        // current bump pointer
//   +32 end (UInt64)        // chunk + totalBytes
//   +40 totalBytes (UInt64) // mmap size (including 64B header)
const ZLC_HDR_BYTES: UInt64 = 64u64
const ZLC_PREV: UInt64 = 0u64
const ZLC_NEXT: UInt64 = 8u64
const ZLC_BASE: UInt64 = 16u64
const ZLC_TOP: UInt64 = 24u64
const ZLC_END: UInt64 = 32u64
const ZLC_TOTAL: UInt64 = 40u64

// LocalRegionFrame pool header (16 bytes): { cap @+0, overflowDepth @+8 }
const ZLF_HDR_BYTES: UInt64 = 16u64
const ZLF_HDR_CAP: UInt64 = 0u64
const ZLF_HDR_OVERFLOW: UInt64 = 8u64

// LocalRegionFrame (48 bytes):
//   +0  ownerFA (UInt64)
//   +8  snapChunk (UInt64)
//   +16 snapTop (UInt64)
//   +24 snapFinCount (UInt64)
//   +32 snapRootCount (UInt64)
//   +40 snapAllocBytes (UInt64)
const ZLF_SIZE: UInt64 = 48u64
const ZLF_OWNER_FA: UInt64 = 0u64
const ZLF_SNAP_CHUNK: UInt64 = 8u64
const ZLF_SNAP_TOP: UInt64 = 16u64
const ZLF_SNAP_FIN: UInt64 = 24u64
const ZLF_SNAP_ROOT: UInt64 = 32u64
const ZLF_SNAP_BYTES: UInt64 = 40u64

// Finalizer pool header (16 bytes): { cap @+0, reserved @+8 }
const ZLFIN_HDR_BYTES: UInt64 = 16u64
const ZLFIN_HDR_CAP: UInt64 = 0u64

// Finalizer entry (16 bytes): { obj @+0, state @+8 (0=PENDING, 1=RUNNING, 2=DONE) }
const ZLFIN_ENTRY_BYTES: UInt64 = 16u64
const ZLFIN_PENDING: UInt64 = 0u64
const ZLFIN_RUNNING: UInt64 = 1u64
const ZLFIN_DONE: UInt64 = 2u64

// LocalRoot entry (16 bytes): { owner @+0, fieldSlot @+8 }
const ZLROOT_HDR_BYTES: UInt64 = 16u64
const ZLROOT_ENTRY_BYTES: UInt64 = 16u64

var g_zLocalState: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zLocalPeek(): UInt64 {
    return zxLoadU64(unsafe { CPointer<UInt64>(inout g_zLocalState) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalState(): UInt64 {
    let cur = zLocalPeek()
    if (cur != 0u64) {
        return cur
    }
    let s = vmemCommitAnon(ZLOC_STATE_BYTES)
    if (s == 0u64) {
        return 0u64
    }
    spinLockInit(CPointer<SpinLock>(zU64ToBytePtr(s + ZLS_LOCK)))
    zSt(s + ZLS_BUDGET_LIMIT, ZLOC_DEFAULT_BUDGET)
    zSt(s + ZLS_BUDGET_USED, 0u64)
    zSt(s + ZLS_ALLOC_BYTES, 0u64)
    let winner = atomicCasValU64(unsafe { CPointer<UInt64>(inout g_zLocalState) }, 0u64, s)
    if (winner != 0u64) {
        let _ = vmemRelease(s, ZLOC_STATE_BYTES)
        return winner
    }
    return s
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalLock(s: UInt64): Unit {
    spinLockAcquire(CPointer<SpinLock>(zU64ToBytePtr(s + ZLS_LOCK)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalUnlock(s: UInt64): Unit {
    spinLockRelease(CPointer<SpinLock>(zU64ToBytePtr(s + ZLS_LOCK)))
}

// A task can park inside a region and resume on another carrier, so its regions
// belong to the task. Only a thread that runs no task uses its OS thread ID.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalOwner(): UInt64 {
    let task = schedLiveCJThreadGetHandle()
    return if (task != 0u64) { task } else { UInt64(Int64(sysCarrierTid())) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalThreadData(create: Bool): UInt64 {
    let s = if (create) { zLocalState() } else { zLocalPeek() }
    if (s == 0u64) {
        return 0u64
    }
    return zLocalOwnerData(s, zLocalOwner(), create)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalOwnerData(s: UInt64, tid: UInt64, create: Bool): UInt64 {
    var i: UInt64 = 0u64
    while (i < ZLOC_MAX_THREADS) {
        let td = s + ZLS_THREAD_TABLE + i * ZLT_SIZE
        let t = zLdAcq(td + ZLT_TID)
        if (t == tid) {
            return td
        }
        if (t == 0u64) {
            break
        }
        i = i + 1u64
    }
    if (!create) {
        return 0u64
    }
    zLocalLock(s)
    i = 0u64
    while (i < ZLOC_MAX_THREADS) {
        let td = s + ZLS_THREAD_TABLE + i * ZLT_SIZE
        let t = zLd(td + ZLT_TID)
        if (t == tid) {
            zLocalUnlock(s)
            return td
        }
        if (t == ZLOC_IDLE_OWNER) {
            zStRel(td + ZLT_TID, tid)
            zLocalUnlock(s)
            return td
        }
        if (t == 0u64 || t == ZRT_RETIRED_TID) {
            let framesBytes = zAlign(ZLF_HDR_BYTES + ZLOC_INIT_FRAMES_PER_THREAD * ZLF_SIZE, 4096u64)
            let finsBytes = zAlign(ZLFIN_HDR_BYTES + ZLOC_INIT_FIN_NODES * ZLFIN_ENTRY_BYTES, 4096u64)
            let rootsBytes = zAlign(ZLROOT_HDR_BYTES + ZLOC_MAX_ROOT_NODES * ZLROOT_ENTRY_BYTES, 4096u64)
            let frames = vmemCommitAnon(framesBytes)
            let fins = vmemCommitAnon(finsBytes)
            let roots = vmemCommitAnon(rootsBytes)
            if (frames == 0u64 || fins == 0u64 || roots == 0u64) {
                if (frames != 0u64) { let _ = vmemRelease(frames, framesBytes) }
                if (fins != 0u64) { let _ = vmemRelease(fins, finsBytes) }
                if (roots != 0u64) { let _ = vmemRelease(roots, rootsBytes) }
                zLocalUnlock(s)
                return 0u64
            }
            zSt(frames + ZLF_HDR_CAP, ZLOC_INIT_FRAMES_PER_THREAD)
            zSt(frames + ZLF_HDR_OVERFLOW, 0u64)
            zSt(fins + ZLFIN_HDR_CAP, ZLOC_INIT_FIN_NODES)
            zSt(roots, 0u64)
            zSt(roots + 8u64, ZLOC_MAX_ROOT_NODES)
            zSt(td + ZLT_HEAD_CHUNK, 0u64)
            zSt(td + ZLT_CUR_CHUNK, 0u64)
            zSt(td + ZLT_FRAMES, frames)
            zSt(td + ZLT_FRAME_DEPTH, 0u64)
            zSt(td + ZLT_FIN_POOL, fins)
            zSt(td + ZLT_FIN_COUNT, 0u64)
            zSt(td + ZLT_ROOT_POOL, roots)
            zStRel(td + ZLT_TID, tid)
            zLocalUnlock(s)
            return td
        }
        i = i + 1u64
    }
    zLocalUnlock(s)
    return 0u64
}

// An attached native thread owns its regions through its own task handle. A
// worker is back on its scheduler handle here, which owns none.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalDetach(): Unit {
    zLocalDetachOwner(zLocalOwner())
}

// An exception can leave a task with open regions. The caller is a running
// mutator, so no pause is visiting its roots.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zLocalTaskExit(task: UInt64): Unit {
    zLocalDetachOwner(task)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalDetachOwner(owner: UInt64): Unit {
    let s = zLocalPeek()
    if (s == 0u64) { return }
    let td = zLocalOwnerData(s, owner, false)
    if (td == 0u64) { return }
    // The registry excludes root visitors, the local lock excludes classifiers.
    zLocalLock(s)
    zLocalShutdownThread(s, td)
    zLocalUnlock(s)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zLocalShutdownThread(s: UInt64, td: UInt64): Unit {
    var chunk = zLd(td + ZLT_HEAD_CHUNK)
    while (chunk != 0u64) {
        let next = zLd(chunk + ZLC_NEXT)
        let total = zLd(chunk + ZLC_TOTAL)
        zSub(s + ZLS_ALLOC_BYTES, zLd(chunk + ZLC_TOP) - zLd(chunk + ZLC_BASE))
        zSub(s + ZLS_BUDGET_USED, total)
        let _ = vmemRelease(chunk, total)
        chunk = next
    }
    let frames = zLd(td + ZLT_FRAMES)
    if (frames != 0u64) {
        let _ = vmemRelease(frames, zAlign(ZLF_HDR_BYTES + zLd(frames + ZLF_HDR_CAP) * ZLF_SIZE, 4096u64))
    }
    let fins = zLd(td + ZLT_FIN_POOL)
    if (fins != 0u64) {
        let _ = vmemRelease(fins, zAlign(ZLFIN_HDR_BYTES + zLd(fins + ZLFIN_HDR_CAP) * ZLFIN_ENTRY_BYTES, 4096u64))
    }
    let roots = zLd(td + ZLT_ROOT_POOL)
    if (roots != 0u64) {
        let _ = vmemRelease(roots, zAlign(ZLROOT_HDR_BYTES + zLd(roots + 8u64) * ZLROOT_ENTRY_BYTES, 4096u64))
    }
    zZero(td + 8u64, ZLT_SIZE - 8u64)
    zStRel(td + ZLT_TID, ZRT_RETIRED_TID)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalAllocatorShutdown(): Unit {
    let s = zLocalPeek()
    if (s == 0u64) {
        return
    }
    var i: UInt64 = 0u64
    while (i < ZLOC_MAX_THREADS) {
        let td = s + ZLS_THREAD_TABLE + i * ZLT_SIZE
        if (zLd(td + ZLT_TID) == 0u64) { break }
        zLocalShutdownThread(s, td)
        i = i + 1u64
    }
    g_zLocalState = 0u64
    let _ = vmemRelease(s, ZLOC_STATE_BYTES)
}

// Returns true iff `addr` lies within any active local-region chunk across all threads.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zIsLocalAddress(addr: UInt64): Bool {
    if (addr == 0u64) {
        return false
    }
    let s = zLocalPeek()
    if (s == 0u64 || zLdAcq(s + ZLS_BUDGET_USED) == 0u64 || zGlobalsIsHeapAddress(addr)) {
        return false
    }
    // An acquire load of the head alone cannot keep the mapping alive.
    // Unlink under this same lock before releasing a region's chunks.
    zLocalLock(s)
    let found = zFindLocalLocked(s, addr)
    zLocalUnlock(s)
    return found
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zFindLocalLocked(s: UInt64, addr: UInt64): Bool {
    var i: UInt64 = 0u64
    while (i < ZLOC_MAX_THREADS) {
        let td = s + ZLS_THREAD_TABLE + i * ZLT_SIZE
        let tid = zLdAcq(td + ZLT_TID)
        if (tid == 0u64) {
            break
        }
        var chunk = zLdAcq(td + ZLT_HEAD_CHUNK)
        while (chunk != 0u64) {
            let base = zLd(chunk + ZLC_BASE)
            let end = zLd(chunk + ZLC_END)
            if (addr >= base && addr < end) {
                return true
            }
            chunk = zLd(chunk + ZLC_NEXT)
        }
        i = i + 1u64
    }
    return false
}

// Visits all registered local-to-heap root slots during GC (`zVisitRuntimeRoots`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zVisitLocalRoots(h: UInt64, mark: Bool): Unit {
    let s = zLocalPeek()
    if (s == 0u64) {
        return
    }
    // Plain local slots carry no epoch bits. Apply only the forwarding
    // table just completed, exactly once, before the mutator resumes.
    let young = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_RELOCATE
    if (!mark && !young && zLdAcq(h + ZH_OLD_PHASE) != Z_PHASE_RELOCATE) { return }
    let which = if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD }
    let cfg = zColor(h)
    var i: UInt64 = 0u64
    while (i < ZLOC_MAX_THREADS) {
        let td = s + ZLS_THREAD_TABLE + i * ZLT_SIZE
        let tid = zLdAcq(td + ZLT_TID)
        if (tid == 0u64) {
            break
        }
        let roots = zLdAcq(td + ZLT_ROOT_POOL)
        if (roots != 0u64) {
            let count = zLdAcq(roots)
            var r: UInt64 = 0u64
            while (r < count) {
                let entry = roots + ZLROOT_HDR_BYTES + r * ZLROOT_ENTRY_BYTES
                let slot = zLd(entry + 8u64)
                if (slot != 0u64) {
                    let target = zLdAcq(slot)
                    if (target != 0u64 && zGlobalsIsHeapAddress(target)) {
                        if (mark) {
                            zMarkObject(h, target, h + ZH_DRIVER_TLS)
                        } else {
                            let resolved = zForwardObject(h, which, target, cfg, false)
                            if (resolved != target) { zStRel(slot, resolved) }
                        }
                    }
                }
                r = r + 1u64
            }
        }
        i = i + 1u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalAddRoot(td: UInt64, owner: UInt64, fieldSlot: UInt64): Unit {
    if (td == 0u64 || fieldSlot == 0u64) {
        return
    }
    var roots = zLd(td + ZLT_ROOT_POOL)
    if (roots == 0u64) {
        return
    }
    let count = zLd(roots)
    let cap = zLd(roots + 8u64)
    // Bound duplicate check to the recent tail window to avoid O(N^2) scans;
    // duplicate local root slots are idempotent during GC and cleared on frame exit.
    var i: UInt64 = if (count > ZLOC_ROOT_DEDUP_WINDOW) { count - ZLOC_ROOT_DEDUP_WINDOW } else { 0u64 }
    while (i < count) {
        if (zLd(roots + ZLROOT_HDR_BYTES + i * ZLROOT_ENTRY_BYTES + 8u64) == fieldSlot) {
            return
        }
        i = i + 1u64
    }
    if (count == cap) {
        let bytes = ZLROOT_HDR_BYTES + cap * ZLROOT_ENTRY_BYTES
        let next = vmemCommitAnon(zAlign(ZLROOT_HDR_BYTES + cap * 2u64 * ZLROOT_ENTRY_BYTES, 4096u64))
        if (next == 0u64) { cjTrap() }
        rawMemCopy(next, roots, bytes)
        zSt(next + 8u64, cap * 2u64)
        zStRel(td + ZLT_ROOT_POOL, next)
        let _ = vmemRelease(roots, zAlign(bytes, 4096u64))
        roots = next
    }
    let entry = roots + ZLROOT_HDR_BYTES + count * ZLROOT_ENTRY_BYTES
    zSt(entry, owner)
    zSt(entry + 8u64, fieldSlot)
    zStRel(roots, count + 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalAllocChunk(s: UInt64, minPayload: UInt64): UInt64 {
    let needed = zAlign(ZLC_HDR_BYTES + minPayload, 4096u64)
    let want = if (needed > ZLOC_DEFAULT_CHUNK_SIZE) { needed } else { ZLOC_DEFAULT_CHUNK_SIZE }
    zLocalLock(s)
    let used = zLdAcq(s + ZLS_BUDGET_USED)
    let limit = zLd(s + ZLS_BUDGET_LIMIT)
    if (used > limit || want > limit - used) {
        zLocalUnlock(s)
        return 0u64
    }
    zAdd(s + ZLS_BUDGET_USED, want)
    zLocalUnlock(s)

    let chunk = vmemCommitAnon(want)
    if (chunk == 0u64) {
        let _ = atomicFetchSubU64(zU64ToU64Ptr(s + ZLS_BUDGET_USED), want)
        return 0u64
    }
    zSt(chunk + ZLC_PREV, 0u64)
    zSt(chunk + ZLC_NEXT, 0u64)
    zSt(chunk + ZLC_BASE, chunk + ZLC_HDR_BYTES)
    zSt(chunk + ZLC_TOP, chunk + ZLC_HDR_BYTES)
    zSt(chunk + ZLC_END, chunk + want)
    zSt(chunk + ZLC_TOTAL, want)
    return chunk
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalAllocBytes(sizeBytes: UInt64): UInt64 {
    let aligned = zAlign(sizeBytes, 8u64)
    if (aligned == 0u64) {
        return 0u64
    }
    let s = zLocalState()
    let td = zLocalThreadData(true)
    if (s == 0u64 || td == 0u64) {
        return 0u64
    }
    var cur = zLd(td + ZLT_CUR_CHUNK)
    if (cur != 0u64) {
        let top = zLd(cur + ZLC_TOP)
        let end = zLd(cur + ZLC_END)
        if (aligned <= end - top) {
            zSt(cur + ZLC_TOP, top + aligned)
            zAdd(s + ZLS_ALLOC_BYTES, aligned)
            zZero(top, aligned)
            return top
        }
        // Check if a recycled next chunk exists
        let next = zLd(cur + ZLC_NEXT)
        if (next != 0u64) {
            let nbase = zLd(next + ZLC_BASE)
            let nend = zLd(next + ZLC_END)
            if (aligned <= nend - nbase) {
                zSt(next + ZLC_TOP, nbase + aligned)
                zSt(td + ZLT_CUR_CHUNK, next)
                zAdd(s + ZLS_ALLOC_BYTES, aligned)
                zZero(nbase, aligned)
                return nbase
            }
        }
    }
    let fresh = zLocalAllocChunk(s, aligned)
    if (fresh == 0u64) {
        return 0u64
    }
    zLocalLock(s)
    if (cur == 0u64) {
        zStRel(td + ZLT_HEAD_CHUNK, fresh)
    } else {
        zSt(fresh + ZLC_PREV, cur)
        zStRel(cur + ZLC_NEXT, fresh)
    }
    zLocalUnlock(s)
    zSt(td + ZLT_CUR_CHUNK, fresh)
    let base = zLd(fresh + ZLC_BASE)
    zSt(fresh + ZLC_TOP, base + aligned)
    zAdd(s + ZLS_ALLOC_BYTES, aligned)
    zZero(base, aligned)
    return base
}

// =============================================================================
// Local Region Lifecycle (`MCC_StartLocalRegion`, `MCC_EndLocalRegion`,
//                         `MCC_AddLocalFinalizer`, `MCC_RemoveLocalFinalizer`,
//                         `CJ_MCC_GetAllocatedLocalObjectSize`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccStartLocalRegion(ownerFA: UInt64): UInt64 {
    let s = zLocalState()
    let td = zLocalThreadData(true)
    if (s == 0u64 || td == 0u64) {
        return 0u64
    }
    var frames = zLd(td + ZLT_FRAMES)
    if (frames == 0u64) {
        return 0u64
    }
    let overflow = zLd(frames + ZLF_HDR_OVERFLOW)
    if (overflow > 0u64) {
        zSt(frames + ZLF_HDR_OVERFLOW, overflow + 1u64)
        return 0u64
    }
    let depth = zLd(td + ZLT_FRAME_DEPTH)
    let cap = zLd(frames + ZLF_HDR_CAP)
    if (depth >= cap) {
        let newCap = cap * 2u64
        let oldBytes = ZLF_HDR_BYTES + cap * ZLF_SIZE
        let newBytes = zAlign(ZLF_HDR_BYTES + newCap * ZLF_SIZE, 4096u64)
        let next = vmemCommitAnon(newBytes)
        if (next == 0u64) {
            // OOM growing frame stack: track overflow depth so the matching
            // EndLocalRegion consumes it instead of popping an outer live frame.
            zSt(frames + ZLF_HDR_OVERFLOW, overflow + 1u64)
            return 0u64
        }
        rawMemCopy(next, frames, oldBytes)
        zSt(next + ZLF_HDR_CAP, newCap)
        zStRel(td + ZLT_FRAMES, next)
        let _ = vmemRelease(frames, zAlign(oldBytes, 4096u64))
        frames = next
    }
    let frame = frames + ZLF_HDR_BYTES + depth * ZLF_SIZE
    let curChunk = zLd(td + ZLT_CUR_CHUNK)
    let curTop = if (curChunk != 0u64) { zLd(curChunk + ZLC_TOP) } else { 0u64 }
    let roots = zLd(td + ZLT_ROOT_POOL)
    zSt(frame + ZLF_OWNER_FA, ownerFA)
    zSt(frame + ZLF_SNAP_CHUNK, curChunk)
    zSt(frame + ZLF_SNAP_TOP, curTop)
    zSt(frame + ZLF_SNAP_FIN, zLd(td + ZLT_FIN_COUNT))
    zSt(frame + ZLF_SNAP_ROOT, if (roots != 0u64) { zLd(roots) } else { 0u64 })
    zSt(frame + ZLF_SNAP_BYTES, zLdAcq(s + ZLS_ALLOC_BYTES))
    zSt(td + ZLT_FRAME_DEPTH, depth + 1u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalAddrInReclaimed(td: UInt64, snapChunk: UInt64, snapTop: UInt64, addr: UInt64): Bool {
    if (addr == 0u64) {
        return true
    }
    var c: UInt64 = 0u64
    if (snapChunk == 0u64) {
        c = zLd(td + ZLT_HEAD_CHUNK)
    } else {
        if (addr >= snapTop && addr < zLd(snapChunk + ZLC_END)) {
            return true
        }
        c = zLd(snapChunk + ZLC_NEXT)
    }
    while (c != 0u64) {
        if (addr >= zLd(c + ZLC_BASE) && addr < zLd(c + ZLC_END)) {
            return true
        }
        c = zLd(c + ZLC_NEXT)
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLocalReclaimChunks(s: UInt64, td: UInt64, snapChunk: UInt64, snapTop: UInt64): Unit {
    var reclaimedBytes: UInt64 = 0u64
    var detach: UInt64 = 0u64
    zLocalLock(s)
    if (snapChunk == 0u64) {
        detach = zLd(td + ZLT_HEAD_CHUNK)
        zStRel(td + ZLT_HEAD_CHUNK, 0u64)
        zSt(td + ZLT_CUR_CHUNK, 0u64)
    } else {
        let oldTop = zLd(snapChunk + ZLC_TOP)
        if (oldTop > snapTop) {
            reclaimedBytes = reclaimedBytes + (oldTop - snapTop)
        }
        zSt(snapChunk + ZLC_TOP, snapTop)
        detach = zLd(snapChunk + ZLC_NEXT)
        zStRel(snapChunk + ZLC_NEXT, 0u64)
        zSt(td + ZLT_CUR_CHUNK, snapChunk)
    }
    zLocalUnlock(s)
    while (detach != 0u64) {
        let next = zLd(detach + ZLC_NEXT)
        let usedInChunk = zLd(detach + ZLC_TOP) - zLd(detach + ZLC_BASE)
        reclaimedBytes = reclaimedBytes + usedInChunk
        let total = zLd(detach + ZLC_TOTAL)
        let _ = vmemRelease(detach, total)
        let _ = atomicFetchSubU64(zU64ToU64Ptr(s + ZLS_BUDGET_USED), total)
        detach = next
    }
    zSub(s + ZLS_ALLOC_BYTES, reclaimedBytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRunFinalizersFrom(td: UInt64, fromIdx: UInt64): Unit {
    // Drain pending finalizers in LIFO order before memory rollback.
    // Pop each entry before invoking its callback and re-read ZLT_FIN_POOL on
    // every iteration so finalizers that register additional finalizers or grow
    // ZLT_FIN_POOL are all drained without stale pool dereferences.
    while (true) {
        let count = zLd(td + ZLT_FIN_COUNT)
        let fins = zLd(td + ZLT_FIN_POOL)
        if (fins == 0u64 || count <= fromIdx) {
            return
        }
        let idx = count - 1u64
        let entry = fins + ZLFIN_HDR_BYTES + idx * ZLFIN_ENTRY_BYTES
        let state = zLd(entry + 8u64)
        let obj = zLd(entry)
        zSt(entry + 8u64, ZLFIN_DONE)
        zSt(td + ZLT_FIN_COUNT, idx)
        if (state == ZLFIN_PENDING && obj != 0u64) {
            let _ = zMccReferenceInvokeFinalize(obj)
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccEndLocalRegion(ownerFA: UInt64): UInt64 {
    let s = zLocalPeek()
    let td = zLocalThreadData(false)
    if (s == 0u64 || td == 0u64) {
        return 0u64
    }
    let frames = zLd(td + ZLT_FRAMES)
    if (frames == 0u64) {
        return 0u64
    }
    let depth = zLd(td + ZLT_FRAME_DEPTH)
    var matchIdx = depth
    var searchIdx = depth
    while (searchIdx > 0u64) {
        searchIdx = searchIdx - 1u64
        let cand = frames + ZLF_HDR_BYTES + searchIdx * ZLF_SIZE
        if (zLd(cand + ZLF_OWNER_FA) == ownerFA) {
            matchIdx = searchIdx
            break
        }
    }
    if (matchIdx == depth) {
        // ownerFA is not on the frame stack: consume an OOM overflow frame if
        // present; otherwise ignore unmatched/foreign End without popping live frames.
        let overflow = zLd(frames + ZLF_HDR_OVERFLOW)
        if (overflow > 0u64) {
            zSt(frames + ZLF_HDR_OVERFLOW, overflow - 1u64)
        }
        return 0u64
    }
    // Matched a live frame at matchIdx: any overflowed frames above it were
    // skipped (e.g., by exception unwinding), so clear overflow before unwinding.
    if (zLd(frames + ZLF_HDR_OVERFLOW) > 0u64) {
        zSt(frames + ZLF_HDR_OVERFLOW, 0u64)
    }

    // Pop and clean up frames from top down to matchIdx (inclusive) so skipped
    // inner frames never strand outer frames.
    while (true) {
        let curDepth = zLd(td + ZLT_FRAME_DEPTH)
        if (curDepth <= matchIdx) {
            break
        }
        let curIdx = curDepth - 1u64
        let curFrames = zLd(td + ZLT_FRAMES)
        if (curFrames == 0u64) {
            break
        }
        let frame = curFrames + ZLF_HDR_BYTES + curIdx * ZLF_SIZE
        // Snapshot all needed frame fields into locals BEFORE calling finalizers
        // (a finalizer may open nested regions that grow/reallocate ZLT_FRAMES).
        let snapChunk = zLd(frame + ZLF_SNAP_CHUNK)
        let snapTop = zLd(frame + ZLF_SNAP_TOP)
        let snapFin = zLd(frame + ZLF_SNAP_FIN)
        let snapRoot = zLd(frame + ZLF_SNAP_ROOT)
        zSt(td + ZLT_FRAME_DEPTH, curIdx)

        // 1. Drain all pending local finalizers registered in this region.
        zRunFinalizersFrom(td, snapFin)

        // Guard against a finalizer leaving an unclosed nested frame above curIdx.
        let postFrames = zLd(td + ZLT_FRAMES)
        if (postFrames != 0u64 && zLd(postFrames + ZLF_HDR_OVERFLOW) > 0u64) {
            zSt(postFrames + ZLF_HDR_OVERFLOW, 0u64)
        }
        if (zLd(td + ZLT_FRAME_DEPTH) > curIdx) {
            zRunFinalizersFrom(td, snapFin)
            zSt(td + ZLT_FRAME_DEPTH, curIdx)
        }

        // 2. Compact local-to-heap root registrations added since snapRoot:
        //    drop slots inside memory being reclaimed while preserving slots
        //    in outer still-live regions (callee writes into caller objects).
        let roots = zLd(td + ZLT_ROOT_POOL)
        if (roots != 0u64) {
            let count = zLd(roots)
            var start = snapRoot
            if (start > count) {
                start = count
            }
            var writeIdx = start
            var readIdx = start
            while (readIdx < count) {
                let srcEntry = roots + ZLROOT_HDR_BYTES + readIdx * ZLROOT_ENTRY_BYTES
                let slotAddr = zLd(srcEntry + 8u64)
                if (!zLocalAddrInReclaimed(td, snapChunk, snapTop, slotAddr)) {
                    if (writeIdx != readIdx) {
                        let dstEntry = roots + ZLROOT_HDR_BYTES + writeIdx * ZLROOT_ENTRY_BYTES
                        zSt(dstEntry, zLd(srcEntry))
                        zSt(dstEntry + 8u64, slotAddr)
                    }
                    writeIdx = writeIdx + 1u64
                }
                readIdx = readIdx + 1u64
            }
            zStRel(roots, writeIdx)
        }

        // 3. Reclaim chunks allocated after snapshot and rewind bump pointer.
        zLocalReclaimChunks(s, td, snapChunk, snapTop)
    }
    // Hand an empty entry to the next task instead of holding it until exit.
    if (zLd(td + ZLT_FRAME_DEPTH) == 0u64 && zLd(td + ZLT_HEAD_CHUNK) == 0u64 &&
        zLd(td + ZLT_FIN_COUNT) == 0u64 && schedLiveCJThreadGetHandle() != 0u64) {
        zStRel(zLd(td + ZLT_ROOT_POOL), 0u64)
        zStRel(td + ZLT_TID, ZLOC_IDLE_OWNER)
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAddLocalFinalizer(obj: UInt64): UInt64 {
    if (obj == 0u64) {
        return 0u64
    }
    let td = zLocalThreadData(true)
    if (td == 0u64) {
        return 0u64
    }
    var fins = zLd(td + ZLT_FIN_POOL)
    if (fins == 0u64) {
        return 0u64
    }
    let count = zLd(td + ZLT_FIN_COUNT)
    let cap = zLd(fins + ZLFIN_HDR_CAP)
    if (count >= cap) {
        let newCap = cap * 2u64
        let oldBytes = ZLFIN_HDR_BYTES + cap * ZLFIN_ENTRY_BYTES
        let newBytes = zAlign(ZLFIN_HDR_BYTES + newCap * ZLFIN_ENTRY_BYTES, 4096u64)
        let next = vmemCommitAnon(newBytes)
        if (next == 0u64) { cjTrap() }
        rawMemCopy(next, fins, oldBytes)
        zSt(next + ZLFIN_HDR_CAP, newCap)
        zStRel(td + ZLT_FIN_POOL, next)
        let _ = vmemRelease(fins, zAlign(oldBytes, 4096u64))
        fins = next
    }
    let entry = fins + ZLFIN_HDR_BYTES + count * ZLFIN_ENTRY_BYTES
    zSt(entry, obj)
    zSt(entry + 8u64, ZLFIN_PENDING)
    zSt(td + ZLT_FIN_COUNT, count + 1u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccRemoveLocalFinalizer(obj: UInt64): UInt64 {
    if (obj == 0u64) {
        return 0u64
    }
    let td = zLocalThreadData(false)
    if (td == 0u64) {
        return 0u64
    }
    let fins = zLd(td + ZLT_FIN_POOL)
    let count = zLd(td + ZLT_FIN_COUNT)
    if (fins == 0u64) {
        return 0u64
    }
    var i: UInt64 = 0u64
    while (i < count) {
        let entry = fins + ZLFIN_HDR_BYTES + i * ZLFIN_ENTRY_BYTES
        if (zLd(entry) == obj && zLd(entry + 8u64) == ZLFIN_PENDING) {
            zSt(entry + 8u64, ZLFIN_RUNNING)
            let _ = zMccReferenceInvokeFinalize(obj)
            let finsAfter = zLd(td + ZLT_FIN_POOL)
            zSt(finsAfter + ZLFIN_HDR_BYTES + i * ZLFIN_ENTRY_BYTES + 8u64, ZLFIN_DONE)
            return 0u64
        }
        i = i + 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetAllocatedLocalObjectSize(): UInt64 {
    let s = zLocalPeek()
    if (s == 0u64) {
        return 0u64
    }
    return zLdAcq(s + ZLS_ALLOC_BYTES)
}

// =============================================================================
// Local Object & Array Allocation (`MCC_NewLocal*`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalObject(klass: UInt64, size: UInt32): UInt64 {
    if (klass == 0u64) {
        return 0u64
    }
    let minBytes = UInt64(OBJECT_HEADER_SIZE)
    let rawBytes = if (UInt64(size) < minBytes) { minBytes } else { UInt64(size) }
    let addr = zLocalAllocBytes(rawBytes)
    if (addr == 0u64) {
        return 0u64
    }
    unsafe { initObjectHeaderRelease(UIntNative(addr), klass, false) }
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalFinalizer(klass: UInt64, size: UInt32): UInt64 {
    return zMccNewLocalObject(klass, size)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalGenericObject(klass: UInt64, size: UInt32): UInt64 {
    return zMccNewLocalObject(klass, size)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalWeakRefObject(klass: UInt64, size: UInt32): UInt64 {
    return zMccNewWeakRefObject(klass, size)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zAllocLocalArrayWithWidth(arrayInfo: UInt64, count: Int64, width: UInt64): UInt64 {
    if (arrayInfo == 0u64 || count < 0) {
        return 0u64
    }
    let bytes = zCalcArrayBytes(count, width)
    if (bytes == 0u64) {
        return 0u64
    }
    let addr = zLocalAllocBytes(bytes)
    if (addr == 0u64) {
        return 0u64
    }
    zSt(addr + 8u64, UInt64(count))
    unsafe { initObjectHeaderRelease(UIntNative(addr), arrayInfo, false) }
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalObjArray(arrayInfo: UInt64, count: Int64): UInt64 {
    return zAllocLocalArrayWithWidth(arrayInfo, count, 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalArray(arrayInfo: UInt64, count: Int64): UInt64 {
    if (arrayInfo == 0u64) {
        return 0u64
    }
    return zAllocLocalArrayWithWidth(arrayInfo, count, zArrayElemWidth(arrayInfo))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalGenericArray(arrayInfo: UInt64, count: Int64): UInt64 {
    if (arrayInfo == 0u64 || zTypeKind(arrayInfo) != TYPE_KIND_RAWARRAY) {
        return 0u64
    }
    return zMccNewLocalArray(arrayInfo, count)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalArray8(arrayInfo: UInt64, count: Int64): UInt64 {
    return zAllocLocalArrayWithWidth(arrayInfo, count, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalArray16(arrayInfo: UInt64, count: Int64): UInt64 {
    return zAllocLocalArrayWithWidth(arrayInfo, count, 2u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalArray32(arrayInfo: UInt64, count: Int64): UInt64 {
    return zAllocLocalArrayWithWidth(arrayInfo, count, 4u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewLocalArray64(arrayInfo: UInt64, count: Int64): UInt64 {
    return zAllocLocalArrayWithWidth(arrayInfo, count, 8u64)
}

// =============================================================================
// Modal Local/Heap Write Barriers (`CJ_MCC_MaybeLocalWrite*`, `CJ_MCC_DemodeWriteRef`,
//                                  `CJ_MCC_AssignLocalGeneric`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccMaybeLocalWriteRef(value: UInt64, owner: UInt64, field: UInt64): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    if (zGlobalsIsHeapAddress(field) || zIsGlobalStruct(owner, field)) {
        return zMccWriteRefFieldStrong(value, owner, field)
    }
    if (zIsLocalAddress(field) && value != 0u64 && zGlobalsIsHeapAddress(value)) {
        let td = zLocalThreadData(true)
        zLocalAddRoot(td, owner, field)
    }
    zStRel(field, value)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccDemodeWriteRef(value: UInt64, owner: UInt64, field: UInt64): UInt64 {
    return zMccMaybeLocalWriteRef(value, owner, field)
}

// Value copies can overlap in either direction.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zRawMemMove(dst: UInt64, src: UInt64, len: UInt64): Unit {
    // A single word is common between reference bits, and is overlap-safe.
    if (len == 8u64 && ((dst | src) & 7u64) == 0u64) {
        zSt(dst, zLd(src))
        return
    }
    rawMemMove(dst, src, len)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCopyMaybeLocalStructImpl(owner: UInt64, dst: UInt64, dstLen: UInt64, srcOwner: UInt64,
    src: UInt64, srcLen: UInt64, gctib: UInt64): Unit {
    if (srcLen == 0u64 || dst == src || dst == 0u64 || src == 0u64 || srcLen > dstLen) {
        return
    }
    if (gctib == 0u64) {
        zRawMemMove(dst, src, srcLen)
        return
    }
    // First copy all bytes safely (handles overlapping non-ref primitive bytes),
    // then replay all reference slots through the proper read + maybe-local write barriers.
    // For overlapping right-shifts, save/replay in reverse order via a small stack-free pass.
    if (dst > src && dst - src < srcLen) {
        // Count ref slots in range, then process from highest offset down.
        var totalSlots: UInt64 = 0u64
        var sCount = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
        var p = UInt64(unsafe { sCount.nextSlotAddr() })
        while (p != 0u64) {
            if (p >= dst && p + 8u64 <= dst + srcLen) {
                totalSlots = totalSlots + 1u64
            }
            p = UInt64(unsafe { sCount.nextSlotAddr() })
        }
        var cursor = srcLen
        var rem = totalSlots
        while (rem > 0u64) {
            var sPick = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
            var idx: UInt64 = 0u64
            var chosenOff: UInt64 = 0u64
            var q = UInt64(unsafe { sPick.nextSlotAddr() })
            while (q != 0u64) {
                if (q >= dst && q + 8u64 <= dst + srcLen) {
                    idx = idx + 1u64
                    if (idx == rem) {
                        chosenOff = q - dst
                        break
                    }
                }
                q = UInt64(unsafe { sPick.nextSlotAddr() })
            }
            if (chosenOff + 8u64 < cursor) {
                zRawMemMove(dst + chosenOff + 8u64, src + chosenOff + 8u64, cursor - (chosenOff + 8u64))
            }
            let v = zMccReadRefField(srcOwner, src + chosenOff)
            let _ = zMccMaybeLocalWriteRef(v, owner, dst + chosenOff)
            cursor = chosenOff
            rem = rem - 1u64
        }
        if (cursor > 0u64) {
            zRawMemMove(dst, src, cursor)
        }
        return
    }
    var cursor: UInt64 = 0u64
    var stream = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
    var slot = UInt64(unsafe { stream.nextSlotAddr() })
    while (slot != 0u64) {
        if (slot >= dst && slot + 8u64 <= dst + srcLen) {
            let off = slot - dst
            if (off > cursor) {
                zRawMemMove(dst + cursor, src + cursor, off - cursor)
            }
            let v = zMccReadRefField(srcOwner, src + off)
            let _ = zMccMaybeLocalWriteRef(v, owner, dst + off)
            cursor = off + 8u64
        }
        slot = UInt64(unsafe { stream.nextSlotAddr() })
    }
    if (cursor < srcLen) {
        zRawMemMove(dst + cursor, src + cursor, srcLen - cursor)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccMaybeLocalWriteStruct(owner: UInt64, dst: UInt64, dstLen: UInt64, src: UInt64,
    srcLen: UInt64, gctib: UInt64): UInt64 {
    zCopyMaybeLocalStructImpl(owner, dst, dstLen, 0u64, src, srcLen, gctib)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccMaybeLocalWriteGeneric(owner: UInt64, field: UInt64, src: UInt64, size: UInt32): UInt64 {
    let sz = UInt64(size)
    if (src == 0u64 || sz == 0u64) {
        return 0u64
    }
    let srcTi = zTypeInfoOf(src)
    let gctib = if (srcTi != 0u64 && zTypeHasRefs(srcTi)) { zLd(srcTi + UInt64(TI64_GCTIB_OFFSET)) } else { 0u64 }
    zCopyMaybeLocalStructImpl(owner, field, sz, src, src + UInt64(OBJECT_HEADER_SIZE), sz, gctib)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAssignLocalGeneric(dst: UInt64, src: UInt64, typeInfo: UInt64): UInt64 {
    if (dst == 0u64 || src == 0u64 || typeInfo == 0u64) {
        return 0u64
    }
    let size = zLd32(typeInfo + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    if (size == 0u64) {
        return 0u64
    }
    let gctib = if (zTypeHasRefs(typeInfo)) { zLd(typeInfo + UInt64(TI64_GCTIB_OFFSET)) } else { 0u64 }
    zCopyMaybeLocalStructImpl(dst, dst + UInt64(OBJECT_HEADER_SIZE), size,
        src, src + UInt64(OBJECT_HEADER_SIZE), size, gctib)
    return 0u64
}
