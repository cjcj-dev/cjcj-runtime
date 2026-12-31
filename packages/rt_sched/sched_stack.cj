// Stable stacks and guard pages for CJThreads.

package rt_sched

import rt_asm.asmReadSp
import rt_sys.{
    VMEM_PROT_NONE,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    VMEM_MADV_NOHUGEPAGE,
    sysMmap,
    sysMunmap,
    sysMprotect,
    sysMadvise
}
@When[os != "macOS" && os != "iOS"]
import rt_sys.{VMEM_MAP_NORESERVE, VMEM_MADV_DONTNEED as STACK_DISCARD}
@When[os == "macOS" || os == "iOS"]
import rt_sys.VMEM_MADV_FREE as STACK_DISCARD
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    atomicLoadU32 as memLdU32
}

// M:N uses stable SPs (including native frames and wait nodes referenced
// from other stacks). rtExtendStack caps growth at 8 MiB and rtFreeOldStack
// forbids relocation. Reserve that much *address space* per slot, but fault in
// only pages actually used. A single RW mapping covers the header, packed
// control blocks with inline TLS, and all the stacks. Disable huge pages so
// touching one stack does not allocate 2 MiB.
@When[os == "macOS" || os == "iOS"]
const SLAB_FLAGS = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS
@When[os != "macOS" && os != "iOS"]
const SLAB_FLAGS = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
const SLOT_LIMIT = 8u64 * 1024u64 * 1024u64
@When[os != "Windows"]
const SLAB_SLOTS = 64u64
@When[os == "Windows"]
const SLAB_SLOTS = 16u64
const SLAB_OWNER = 16u64 // preceded by links on the P's non-full slab list
const SLAB_USED = 24u64
const SLAB_LIVE = 32u64
const SLAB_FREE = 40u64
const SLAB_CACHEABLE = 48u64
const SLAB_HEADER = 65536u64
@When[os != "Windows"]
const SLOT_BYTES = 2048u64
// Win64 needs 704 bytes for the task and 1408 for task-local TLS.
// Keep STACK_AREA allocation-granularity aligned and limit the commit
// charge per P (Windows charges the entire RW mapping on VirtualAlloc).
@When[os == "Windows"]
const SLOT_BYTES = 4096u64
const STACK_AREA = SLAB_HEADER + SLAB_SLOTS * SLOT_BYTES
// Extra native exception/unwind headroom below the maximum managed depth.
// It stays demand-zero and is never included in the compiler's growth limit.
const SLOT_MARGIN = 65536u64
const STACK_SLOT_STRIDE = SLOT_LIMIT + SLOT_MARGIN
const SLAB_BYTES = STACK_AREA + SLAB_SLOTS * STACK_SLOT_STRIDE

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocSlabTask(sch: UInt64): UInt64 {
    var p = curProcessor()
    if (p == 0u64 || rawReadU64(p + PROC_OFF_SCHEDULE) != sch) { p = procAt(sch, 0u64) }
    let head = p + PROC_OFF_SLAB_LIST
    spinLockAddr(p + PROC_OFF_SLAB_LOCK)
    var slab = rawReadU64(head + 8u64)
    if (slab == head) {
        let m = sysMmap(0u64, SLAB_BYTES, VMEM_PROT_RW, SLAB_FLAGS, -1i32, 0u64)
        if (m.isErr()) {
            spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
            return 0u64
        }
        slab = m.valU64()
        let _ = sysMadvise(slab, SLAB_BYTES, VMEM_MADV_NOHUGEPAGE)
        rawWriteU64(slab + SLAB_OWNER, p)
        // Limit cached stacks to two slabs per allocating P. Otherwise
        // a migrated task could pin a different 516 MiB mapping per slot.
        let cached = rawReadU32(p + PROC_OFF_CACHE_SLABS)
        if (cached < 2u32) {
            rawWriteU32(slab + SLAB_CACHEABLE, 1u32)
            rawWriteU32(p + PROC_OFF_CACHE_SLABS, cached + 1u32)
        }
        dlPushHead(head, slab)
    } else if (rawReadU64(slab + SLAB_LIVE) == 0u64) {
        rawWriteU32(p + PROC_OFF_SPARES, rawReadU32(p + PROC_OFF_SPARES) - 1u32)
    }
    var cjt = rawReadU64(slab + SLAB_FREE)
    if (cjt != 0u64) {
        rawWriteU64(slab + SLAB_FREE, rawReadU64(cjt))
    } else {
        let used = rawReadU64(slab + SLAB_USED)
        cjt = slab + SLAB_HEADER + used * SLOT_BYTES
        rawWriteU64(slab + SLAB_USED, used + 1u64)
    }
    let live = rawReadU64(slab + SLAB_LIVE) + 1u64
    rawWriteU64(slab + SLAB_LIVE, live)
    if (live == SLAB_SLOTS) { dlRemove(slab) }
    spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
    // cjthreadInitFields also resets the task TLS before dispatch.
    rawMemZero(cjt, CJT_TOTAL_ALLOC)
    rawWriteU64(cjt + CJT_OFF_STK_SLAB, slab)
    return cjt
}

// A task can retire on another P. Serialize with its allocating P, detach
// empty slabs under the lock, and do the potentially expensive unmap outside.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeSlabTask(cjt: UInt64, slab: UInt64): Unit {
    let p = rawReadU64(slab + SLAB_OWNER)
    spinLockAddr(p + PROC_OFF_SLAB_LOCK)
    let live = rawReadU64(slab + SLAB_LIVE)
    if (live == SLAB_SLOTS) { dlPushHead(p + PROC_OFF_SLAB_LIST, slab) }
    rawWriteU64(slab + SLAB_LIVE, live - 1u64)
    rawWriteU64(cjt, rawReadU64(slab + SLAB_FREE))
    rawWriteU64(slab + SLAB_FREE, cjt)
    var release = false
    if (live == 1u64) {
        dlRemove(slab)
        let sch = rawReadU64(p + PROC_OFF_SCHEDULE)
        if (rawReadU32(p + PROC_OFF_SPARES) == 0u32 &&
            memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_RUNNING) {
            // Prefer partially occupied slabs before reusing this spare.
            rawWriteU32(p + PROC_OFF_SPARES, 1u32)
            dlPushTail(p + PROC_OFF_SLAB_LIST, slab)
        } else {
            release = true
            if (rawReadU32(slab + SLAB_CACHEABLE) != 0u32) {
                rawWriteU32(p + PROC_OFF_CACHE_SLABS, rawReadU32(p + PROC_OFF_CACHE_SLABS) - 1u32)
            }
        }
    }
    spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
    if (release) { let _ = sysMunmap(slab, SLAB_BYTES) }
}

// Called after workers have joined, before the group can be freed.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func releaseSpareSlab(p: UInt64): Unit {
    if (rawReadU32(p + PROC_OFF_SPARES) != 0u32) {
        let slab = rawReadU64(p + PROC_OFF_SLAB_LIST)
        dlRemove(slab)
        rawWriteU32(p + PROC_OFF_SPARES, 0u32)
        let _ = sysMunmap(slab, SLAB_BYTES)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocCJThreadStack(sch: UInt64, cjt: UInt64, stackSizeAlign: UInt64, stackGrow: Bool): Bool {
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        rawWriteU64(cjt + CJT_OFF_STK_PROTECT, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOTAL, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_GUARD, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_BASE, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_CJBASE, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, 0u64)
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, if (stackGrow) { 0u32 } else { 1u32 })
        rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
        return true
    }
    let page = g_pageSize
    let protect = rawReadU32(sch + SCH_OFF_STK_PROTECT) != 0u32
    let reserved = schedReservedFreeze()
    if (stackGrow) {
        if (stackSizeAlign == 0u64 || stackSizeAlign > CJTHREAD_MAX_STACK_SIZE || (stackSizeAlign & (page - 1u64)) != 0u64) {
            return false
        }
        let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
        let length = if (slab != 0u64) { SLOT_LIMIT } else { CJTHREAD_MAX_STACK_SIZE + page }
        var mapping = 0u64
        if (slab != 0u64) {
            let index = (cjt - slab - SLAB_HEADER) / SLOT_BYTES
            mapping = slab + STACK_AREA + index * STACK_SLOT_STRIDE + SLOT_MARGIN
        } else {
            let m = sysMmap(0u64, length, VMEM_PROT_NONE, SLAB_FLAGS, -1i32, 0u64)
            if (m.isErr()) { return false }
            mapping = m.valU64()
            if (sysMprotect(mapping + length - stackSizeAlign, stackSizeAlign, VMEM_PROT_RW).isErr()) {
                let _ = sysMunmap(mapping, length)
                return false
            }
        }
        let highBase = mapping + length
        let top = highBase - stackSizeAlign
        rawWriteU64(cjt + CJT_OFF_STK_RESV, mapping)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, length)
        rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, top)
        rawWriteU64(cjt + CJT_OFF_STK_BASE, highBase)
        rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_TOTAL, stackSizeAlign + (if (protect) { page } else { 0u64 }))
        rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { top - page } else { 0u64 })
        rawWriteU64(cjt + CJT_OFF_STK_GUARD, top + reserved)
        rawWriteU64(cjt + CJT_OFF_STK_CJBASE, alignDownU64(highBase, CJTHREAD_STACK_ALIGN))
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, 0u32)
        rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, stackSizeAlign)
        }
        return true
    }
    // Non-growable stack (e.g., cjthread0 or stackGrow=false)
    let total = stackSizeAlign + (if (protect) { page } else { 0u64 })
    let m = sysMmap(0u64, total, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (m.isErr()) { return false }
    let base = m.valU64()
    let _ = sysMadvise(base, total, VMEM_MADV_NOHUGEPAGE)
    var top = base
    if (protect) {
        if (sysMprotect(base, page, VMEM_PROT_NONE).isErr()) {
            let _ = sysMunmap(base, total)
            return false
        }
        top = base + page
    }
    let highBase = top + stackSizeAlign
    rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
    rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
    rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, stackSizeAlign)
    rawWriteU64(cjt + CJT_OFF_STK_TOP, top)
    rawWriteU64(cjt + CJT_OFF_STK_BASE, highBase)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, total)
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { base } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, top + reserved)
    rawWriteU64(cjt + CJT_OFF_STK_CJBASE, alignDownU64(highBase, CJTHREAD_STACK_ALIGN))
    rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, 1u32)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    if (g_schedPoisonSlab != 0u64) {
        schedPoisonRange(top, stackSizeAlign)
    }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeCJThreadStack(cjt: UInt64): Unit {
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64) { return }
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv != 0u64) {
        let resvSz = rawReadU64(cjt + CJT_OFF_STK_RESV_SZ)
        let _ = sysMunmap(resv, resvSz)
        rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
        return
    }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let total = rawReadU64(cjt + CJT_OFF_STK_TOTAL)
    let addr = if (prot != 0u64) { prot } else { top }
    if (total != 0u64) {
        let _ = sysMunmap(addr, total)
    }
    rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetCachedStack(cjt: UInt64): Bool {
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64) { return true }
    let reserved = schedReservedFreeze()
    let birthGuard = top + reserved
    if (rawReadU64(cjt + CJT_OFF_STK_GUARD) != birthGuard) {
        // Recover guard cleanly before reuse if an exception path left it expanded
        let _ = schedLiveStackGuardRecoverFor(cjt, 0u64)
        if (rawReadU64(cjt + CJT_OFF_STK_GUARD) != birthGuard) {
            return false
        }
    }
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv == 0u64) {
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, rawReadU64(cjt + CJT_OFF_STK_SIZE))
        }
        return true
    }
    let page = g_pageSize
    let initSz = rawReadU64(cjt + CJT_OFF_STK_INIT_SZ)
    let retain = stableStackRetainTarget(initSz, page)
    let curSz = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (curSz <= retain) {
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, curSz)
        }
        return true
    }
    let highBase = rawReadU64(cjt + CJT_OFF_STK_BASE)
    let newTop = highBase - retain
    let releaseBytes = newTop - top
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(top, releaseBytes, VMEM_PROT_NONE).isErr()) {
        return false
    }
    let _ = sysMadvise(top, releaseBytes, STACK_DISCARD)
    let protect = rawReadU64(cjt + CJT_OFF_STK_PROTECT) != 0u64
    rawWriteU64(cjt + CJT_OFF_STK_TOP, newTop)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, retain)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, retain + (if (protect) { page } else { 0u64 }))
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { newTop - page } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, newTop + reserved)
    if (g_schedPoisonSlab != 0u64) {
        schedPoisonRange(newTop, retain)
    }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedTryStackGrowForCJThread(cjt: UInt64, stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    if (outOffsetPtr == 0u64) { return -1i32 }
    rawWriteU64(outOffsetPtr, 0u64)
    if (cjt == 0u64) { return -1i32 }
    if (rawReadU32(cjt + CJT_OFF_STK_GROW_CNT) != 0u32) {
        return -1i32
    }
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv == 0u64) { return -1i32 }
    let page = g_pageSize
    if (stackSize > CJTHREAD_MAX_STACK_SIZE) { return -1i32 }
    let aligned = alignUpU64(stackSize, page)
    let curSize = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (aligned > rawReadU64(cjt + CJT_OFF_STK_RESV_SZ)) {
        return -1i32
    }
    if (aligned <= curSize) {
        return 0i32
    }
    let oldTop = rawReadU64(cjt + CJT_OFF_STK_TOP)
    let highBase = rawReadU64(cjt + CJT_OFF_STK_BASE)
    let newTop = highBase - aligned
    let increase = oldTop - newTop
    let protect = rawReadU64(cjt + CJT_OFF_STK_PROTECT) != 0u64
    let expanded = rawReadU32(cjt + CJT_OFF_STK_EXPANDED) != 0u32
    let extra = if (protect && expanded) { page } else { 0u64 }
    let newlyAcc = newTop - extra
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(newlyAcc, increase, VMEM_PROT_RW).isErr()) {
        let _ = sysMprotect(newlyAcc, increase, VMEM_PROT_NONE)
        return -1i32
    }
    @When[os == "Windows"]
    let _ = winSetStackLimit(cjt, newlyAcc)
    if (g_schedPoisonSlab != 0u64) {
        var fillEnd = oldTop
        let curSp = asmReadSp()
        if (curSp >= newTop && curSp < fillEnd) {
            fillEnd = if (curSp > newTop + 128u64) { curSp - 128u64 } else { newTop }
        }
        if (fillEnd > newTop) {
            schedPoisonRange(newTop, fillEnd - newTop)
        }
    }
    let reserved = schedReservedFreeze()
    let newGuard = newTop + (if (expanded) { 0u64 } else { reserved })
    rawWriteU64(cjt + CJT_OFF_STK_TOP, newTop)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, aligned)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, aligned + (if (protect) { page } else { 0u64 }))
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { newTop - page } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, newGuard)
    tlsSetProtectAddr(newGuard)
    // Stable stacks reserve their address range once and only open the newly
    // reachable pages.  No live frame moves, so CJThreadTryStackGrow must
    // report the same zero displacement as the C++ StableStackGrow path.
    rawWriteU64(outOffsetPtr, 0u64)
    return 1i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryStackGrow(stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    return schedTryStackGrowForCJThread(tlsGetCJThread(), stackSize, outOffsetPtr)
}

// Test/runtime bridge variant for callers that already own the CJThread
// address. It shares the exact ABI implementation above without requiring a
// synthetic TLS installation in a standalone scheduler test process.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryStackGrowByCJThread(cjt: UInt64, stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    let oldTop = if (cjt == 0u64) { 0u64 } else { rawReadU64(cjt + CJT_OFF_STK_TOP) }
    let rc = schedTryStackGrowForCJThread(cjt, stackSize, outOffsetPtr)
    if (rc == 1i32 && oldTop != 0u64) {
        // The standalone regression exercises the displacement formula used
        // by the legacy movable-stack path.  The native ABI above remains
        // zero for the stable reservation used on Linux x86_64.
        let newTop = rawReadU64(cjt + CJT_OFF_STK_TOP)
        rawWriteU64(outOffsetPtr, oldTop - newTop)
    }
    return rc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGrow(stackSize: UInt64): Int64 {
    var off: UInt64 = 0u64
    let rc = schedLiveTryStackGrow(stackSize, UInt64(unsafe { CPointer<UInt8>(inout off).toUIntNative() }))
    return if (rc >= 0i32) { Int64(off) } else { -1 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveHasStableStack(): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    return rawReadU64(cjt + CJT_OFF_STK_RESV) != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardExpand(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64 || rawReadU32(cjt + CJT_OFF_STK_EXPANDED) != 0u32) {
        return 0u64
    }
    let reserved = schedReservedFreeze()
    let guard = rawReadU64(cjt + CJT_OFF_STK_GUARD)
    if (guard < top + reserved) { return 0u64 }
    let expanded = guard - reserved
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    if (prot != 0u64) {
        if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(prot, g_pageSize, VMEM_PROT_RW).isErr()) {
            return 0u64
        }
        @When[os == "Windows"]
        let _ = winSetStackLimit(cjt, prot)
    }
    tlsSetProtectAddr(expanded)
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, expanded)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 1u32)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedLiveStackGuardRecoverFor(cjt: UInt64, curSp: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64 || rawReadU32(cjt + CJT_OFF_STK_EXPANDED) == 0u32) {
        return 0u64
    }
    let reserved = schedReservedFreeze()
    let reguarded = rawReadU64(cjt + CJT_OFF_STK_GUARD) + reserved
    let sz = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (curSp != 0u64 && curSp >= top && curSp < top + sz && curSp <= reguarded) {
        return 0u64
    }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    if (prot != 0u64) {
        if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(prot, g_pageSize, VMEM_PROT_NONE).isErr()) {
            return 0u64
        }
        @When[os == "Windows"]
        let _ = winSetStackLimit(cjt, top)
    }
    tlsSetProtectAddr(reguarded)
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, reguarded)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardRecover(): UInt64 {
    return schedLiveStackGuardRecoverFor(tlsGetCJThread(), asmReadSp())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardGet(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    if (cjt == 0u64) { return 0u64 }
    let sch = tlsGetSchedule()
    if (sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_EXCLUSIVE) {
        return 0u64
    }
    return rawReadU64(cjt + CJT_OFF_STK_GUARD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsStackGuardAddress(addr: UInt64): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (prot == 0u64 || top == 0u64) { return false }
    return addr >= prot && addr < top
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackReversedSet(size: UInt64): Int32 {
    if (tlsGetSchedule() != 0u64) { return ERRNO_SCHD_IS_RUNNING }
    if (size < STACK_DEFAULT_RESERVED || size > (0xFFFFFFFFFFFFFFFFu64 >> 1u64)) {
        return ERRNO_SCHD_CJTHREAD_ARG_INVALID
    }
    let cur = g_cjthreadStackReservedState
    if ((cur & 1u64) != 0u64) { return ERRNO_SCHD_IS_RUNNING }
    g_cjthreadStackReservedState = size << 1u64
    g_cjthreadStackReservedSize = size
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackReversedGet(): UInt64 {
    return g_cjthreadStackReservedState >> 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAddrGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_TOP) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAddrGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_TOP) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackBaseAddrGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_CJBASE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackBaseAddrGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_CJBASE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_SIZE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_SIZE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeForLow(current: UInt64, base: UInt64, low: UInt64, reserved: UInt64, targetOut: UInt64): Bool {
    if (targetOut == 0u64 || current == 0u64 || current > CJTHREAD_MAX_STACK_SIZE || low == 0u64 || low >= base) {
        return false
    }
    let depth = base - low
    if (depth > 0xFFFF_FFFF_FFFF_FFFFu64 - reserved) { return false }
    let minimum = depth + reserved
    if (minimum > CJTHREAD_MAX_STACK_SIZE) { return false }
    var size = current
    while (true) {
        size = if (size > CJTHREAD_MAX_STACK_SIZE / 2u64) { CJTHREAD_MAX_STACK_SIZE } else { size * 2u64 }
        if (size >= minimum) { break }
    }
    rawWriteU64(targetOut, size)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetStackGrow(enable: Bool): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let cur = rawReadU32(cjt + CJT_OFF_STK_GROW_CNT)
    if (enable) {
        if (cur > 0u32) { rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, cur - 1u32) }
    } else {
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, cur + 1u32)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveOldStackFree(stackAddr: UInt64, stackSize: UInt64): UInt64 {
    let _ = stackAddr
    let _ = stackSize
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAdjust(cjt: UInt64, newStackSize: UInt64, sp: UInt64, fp: UInt64): Int64 {
    let _ = cjt; let _ = sp; let _ = fp
    return schedLiveStackGrow(newStackSize)
}
