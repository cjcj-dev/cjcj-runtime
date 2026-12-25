// Layer 1a (`rt_mem`) — Zero-Allocation Synchronization Primitives
// (`SpinLock`, `TicketLock`, `FutexMutex` + Clean `StoreBarrierBuffer` ABI Proof)
//
// Eliminates `std::mutex` (40B x86_64 glibc / 48B aarch64 glibc / 64B Apple arm64 / 80B Win64 MSVC),
// `pthread_spinlock_t` (`Base/SpinLock.h:29`), and naive TAS (`Base/AtomicSpinLock.h:21`):
//   - `SpinLock` (4 bytes): TTAS + `SpinBackoff` (`PAUSE`/`YIELD` -> `sched_yield`)
//   - `TicketLock` (8 bytes): Strictly FIFO-fair ticket lock for bounded critical sections
//   - `FutexMutex` (4 bytes): Drepper 3-state kernel-parked mutex (`0=unlocked`, `1=locked`,
//     `2=contended`) over `rt_sys.osAddrWait32` / `osAddrWakeOne32` (`SYS_futex` on Linux,
//     `__ulock_wait2` on macOS, `WaitOnAddress` on Windows). Zero syscalls when uncontended!

package rt_mem

import rt_sys.*

// =============================================================================
// 1. `SpinLock` (4-byte TTAS Lock)
// =============================================================================

@C
public struct SpinLock {
    public var state: UInt32 = 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func spinLockInit(lockPtr: CPointer<SpinLock>): Unit {
    atomicStoreReleaseU32(CPointer<UInt32>(lockPtr), 0u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func spinLockTryLock(lockPtr: CPointer<SpinLock>): Bool {
    let wordPtr = CPointer<UInt32>(lockPtr)
    if (atomicLoadU32(wordPtr, MEMORY_ORDER_RELAXED) != 0u32) {
        return false
    }
    return atomicCasBoolU32(wordPtr, 0u32, 1u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func spinLockAcquire(lockPtr: CPointer<SpinLock>): Unit {
    let wordPtr = CPointer<UInt32>(lockPtr)
    if (atomicLoadU32(wordPtr, MEMORY_ORDER_RELAXED) == 0u32 &&
        atomicCasBoolU32(wordPtr, 0u32, 1u32)) {
        return
    }
    var backoff = SpinBackoff()
    while (true) {
        if (atomicLoadU32(wordPtr, MEMORY_ORDER_RELAXED) == 0u32 &&
            atomicCasBoolU32(wordPtr, 0u32, 1u32)) {
            return
        }
        backoff.step()
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func spinLockRelease(lockPtr: CPointer<SpinLock>): Unit {
    atomicStoreReleaseU32(CPointer<UInt32>(lockPtr), 0u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func spinLockIsHeld(lockPtr: CPointer<SpinLock>): Bool {
    return atomicLoadAcquireU32(CPointer<UInt32>(lockPtr)) != 0u32
}

// =============================================================================
// 2. `TicketLock` (8-byte, 8B-Aligned Strictly FIFO-Fair Spin Lock)
// =============================================================================
// Packed as a single `UInt64` (`low 32b = nextTicket @ +0`, `high 32b = nowServing @ +4`
// on little-endian LP64 x86_64 & AArch64) with `@C[align: 8]`. This guarantees
// `sizeOf<TicketLock>() == 8` AND `alignOf<TicketLock>() == 8` both intra-package
// and across `.cjo` package imports (preventing AArch64 `ldaxr x3` `SIGBUS` on
// `ticketLockTryLock` even before `CjoDeclWriter.cj` `@C[align]` serialization lands).

@C[align: 8]
public struct TicketLock {
    public var packedTickets: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func nextTicket(): UInt32 {
        return UInt32(packedTickets & 0xFFFF_FFFFu64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func nowServing(): UInt32 {
        return UInt32(packedTickets >> 32u64)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func ticketLockInit(lockPtr: CPointer<TicketLock>): Unit {
    atomicStoreReleaseU64(CPointer<UInt64>(lockPtr), 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ticketNowServingPtr(lockPtr: CPointer<TicketLock>): CPointer<UInt32> {
    let base = UInt64(lockPtr.toUIntNative())
    return RawAddr.make(base + 4u64).toU32Ptr()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ticketLockTryLock(lockPtr: CPointer<TicketLock>): Bool {
    // Atomic 64-bit CAS on `(nextTicket, nowServing)` packed in a single 64-bit word!
    let packedPtr = CPointer<UInt64>(lockPtr)
    let cur = atomicLoadU64(packedPtr, MEMORY_ORDER_RELAXED)
    let nextT = UInt32(cur & 0xFFFF_FFFFu64)
    let servT = UInt32(cur >> 32u64)
    if (nextT != servT) {
        return false
    }
    let nextPlus1 = nextT + 1u32
    let desired = UInt64(nextPlus1) | (UInt64(servT) << 32u64)
    return atomicCasBoolU64(packedPtr, cur, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ticketLockAcquire(lockPtr: CPointer<TicketLock>): Unit {
    let nextPtr = CPointer<UInt32>(lockPtr)
    let servPtr = ticketNowServingPtr(lockPtr)
    let myTicket = atomicFetchAddU32(nextPtr, 1u32)
    var spins: UInt32 = 0u32
    while (true) {
        let curServing = atomicLoadAcquireU32(servPtr)
        if (curServing == myTicket) {
            return
        }
        // Proportional pause: threads further back in the FIFO queue pause slightly longer
        let distance = myTicket - curServing
        var k: UInt32 = 0u32
        let pauseBudget = if (distance < 8u32) { distance } else { 8u32 }
        while (k < pauseBudget) {
            cpuPause()
            k = k + 1u32
        }
        spins = spins + 1u32
        if (spins >= 512u32) {
            sysSchedYield()
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func ticketLockRelease(lockPtr: CPointer<TicketLock>): Unit {
    let servPtr = ticketNowServingPtr(lockPtr)
    let cur = atomicLoadU32(servPtr, MEMORY_ORDER_RELAXED)
    atomicStoreReleaseU32(servPtr, cur + 1u32)
}

// =============================================================================
// 3. `FutexMutex` (4-byte Drepper 3-State Kernel-Parked Lock — Replaces `std::mutex`)
// =============================================================================
// States:
//   0 (`FUTEX_MUTEX_UNLOCKED`)         : free
//   1 (`FUTEX_MUTEX_LOCKED`)           : held, no kernel waiters
//   2 (`FUTEX_MUTEX_LOCKED_CONTENDED`) : held, >= 1 thread may be sleeping in futex/ulock/WaitOnAddress

public const FUTEX_MUTEX_UNLOCKED: UInt32 = 0u32
public const FUTEX_MUTEX_LOCKED: UInt32 = 1u32
public const FUTEX_MUTEX_CONTENDED: UInt32 = 2u32
public const FUTEX_MUTEX_SPIN_BUDGET: UInt32 = 64u32

@C
public struct FutexMutex {
    public var state: UInt32 = 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func futexMutexInit(mtxPtr: CPointer<FutexMutex>): Unit {
    atomicStoreReleaseU32(CPointer<UInt32>(mtxPtr), FUTEX_MUTEX_UNLOCKED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func futexMutexTryLock(mtxPtr: CPointer<FutexMutex>): Bool {
    let statePtr = CPointer<UInt32>(mtxPtr)
    if (atomicLoadU32(statePtr, MEMORY_ORDER_RELAXED) != FUTEX_MUTEX_UNLOCKED) {
        return false
    }
    return atomicCasBoolU32(statePtr, FUTEX_MUTEX_UNLOCKED, FUTEX_MUTEX_LOCKED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func futexMutexLock(mtxPtr: CPointer<FutexMutex>): Unit {
    let statePtr = CPointer<UInt32>(mtxPtr)
    var c = atomicCasValU32(statePtr, FUTEX_MUTEX_UNLOCKED, FUTEX_MUTEX_LOCKED)
    if (c == FUTEX_MUTEX_UNLOCKED) {
        return
    }

    // Adaptive short spin while uncontended-locked (`c == 1`) before paying kernel futex trap
    var spins: UInt32 = 0u32
    while (c == FUTEX_MUTEX_LOCKED && spins < FUTEX_MUTEX_SPIN_BUDGET) {
        cpuPause()
        spins = spins + 1u32
        let probe = atomicLoadU32(statePtr, MEMORY_ORDER_RELAXED)
        if (probe == FUTEX_MUTEX_UNLOCKED) {
            c = atomicCasValU32(statePtr, FUTEX_MUTEX_UNLOCKED, FUTEX_MUTEX_LOCKED)
            if (c == FUTEX_MUTEX_UNLOCKED) {
                return
            }
        } else {
            c = probe
        }
    }

    if (c != FUTEX_MUTEX_CONTENDED) {
        c = atomicExchangeU32(statePtr, FUTEX_MUTEX_CONTENDED)
    }
    while (c != FUTEX_MUTEX_UNLOCKED) {
        let _ = osAddrWait32(statePtr, FUTEX_MUTEX_CONTENDED, 0u64)
        c = atomicExchangeU32(statePtr, FUTEX_MUTEX_CONTENDED)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func futexMutexUnlock(mtxPtr: CPointer<FutexMutex>): Unit {
    let statePtr = CPointer<UInt32>(mtxPtr)
    // Fast release: exchange to UNLOCKED; only enter kernel if state was CONTENDED (2)!
    let prev = atomicExchangeU32(statePtr, FUTEX_MUTEX_UNLOCKED)
    if (prev == FUTEX_MUTEX_CONTENDED) {
        let _ = osAddrWakeOne32(statePtr)
    }
}

// =============================================================================
// 4. Stage-C Clean `StoreBarrierBuffer` Layout Proof (`#371` & `zStoreBarrierBuffer.hpp:50-108`)
// =============================================================================
// In C++ (`zStoreBarrierBuffer.hpp:50-68`), placing `lastProcessedColor` (8B) +
// `lastInstalledColor` (8B) + `std::mutex basePointerLock` (40B x86_64 glibc / 48B aarch64 glibc /
// 64B macOS arm64) + `basePointers[32]` (256B) BEFORE `current` pushed `current` from `+512` out
// to platform-specific `+824` / `+832` / `+848` (+312B..+336B drift!).
//
// In pure Cangjie (`StoreBarrierBufferClean`), `current` immediately follows `buffer[32]` at
// target-invariant `+512`, and `FutexMutex` shrinks `basePointerLock` from 40-64B to 4B!

public const STORE_BARRIER_BUFFER_CLEAN_CURRENT_OFFSET: UInt64 = 512u64

@C
public struct StoreBarrierEntryClean {
    public var fieldPtr: UInt64 = 0u64  // +0
    public var prevColor: UInt64 = 0u64 // +8 (16B entry)
}

@C
public struct StoreBarrierBufferClean {
    public var buffer: VArray<StoreBarrierEntryClean, $32> =
        VArray<StoreBarrierEntryClean, $32>(repeat: StoreBarrierEntryClean()) // +0..+511 (512B)
    public var current: UInt64 = 512u64                                       // +512 (target-invariant!)
    public var lastProcessedColor: UInt64 = 0u64                              // +520
    public var lastInstalledColor: UInt64 = 0u64                              // +528
    public var basePointers: VArray<UInt64, $32> = VArray<UInt64, $32>(repeat: 0u64) // +536..+791 (256B)
    public var basePointerLock: FutexMutex = FutexMutex()                     // +792..+795 (4B, zero std::mutex!)
    public var detached: UInt32 = 0u32                                        // +796..+799
    public var ownerMutator: UInt64 = 0u64                                    // +800..+807 (total = 808B vs 848-872B C++)
}
