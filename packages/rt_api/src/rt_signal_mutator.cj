// Layer 4 (`rt_api`) — Signal routing and mutator saferegion / suspension state
//
// Logic behind `Signal/SignalStack.cpp`, `Signal/SignalUtils.cpp`, `Mutator/Mutator.{h,cpp}`
// and `Mutator/MutatorManager.cpp` when `CJCJ_SELFHOST_MUTATOR_SIG` is on. The storage stays
// in the C++ objects: callers pass field addresses, so no `Mutator` offset is encoded here and
// nothing is mapped lazily (these functions run inside signal handlers and STW polls).
//
// Only atomics and raw loads/stores: no locks, no syscalls, no allocation. Functions that are
// `void` in C++ return `UInt64`, because a `Unit` result changes the C++ calling convention.

package rt_api

import rt_mem.{
    atomicLoadU32,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicExchangeU32,
    atomicFetchAddU32,
    atomicFetchOrU32,
    atomicFetchAndU32,
    atomicCasBoolU32,
    atomicLoadU64,
    atomicFenceSeqCst,
    rawReadU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    MEMORY_ORDER_SEQ_CST
}

// Darwin has distinct signal numbers and sigaction flag bits.
const RT_SIGILL: Int32 = 4i32
const RT_SIGTRAP: Int32 = 5i32
const RT_SIGABRT: Int32 = 6i32
@When[os == "macOS" || os == "iOS"]
const RT_SIGBUS: Int32 = 10i32
@When[os != "macOS" && os != "iOS"]
const RT_SIGBUS: Int32 = 7i32
const RT_SIGFPE: Int32 = 8i32
const RT_SIGSEGV: Int32 = 11i32
const RT_SIGPIPE: Int32 = 13i32
const RT_SIGXFSZ: Int32 = 25i32
public const RT_SIG_NSIG: Int32 = 65i32
const RT_SIG_PENDING_CAP: Int32 = RT_SIG_NSIG + 1i32

public const RT_SIG_ROUTE_CHAIN: Int32 = 0i32
public const RT_SIG_ROUTE_PLATFORM: Int32 = 1i32
public const RT_SIG_ROUTE_NOTIFY: Int32 = 2i32

@When[os == "macOS" || os == "iOS"]
const RT_SA_SIGINFO: UInt32 = 0x40u32
@When[os != "macOS" && os != "iOS"]
const RT_SA_SIGINFO: UInt32 = 0x4u32
@When[os == "macOS" || os == "iOS"]
const RT_SA_NODEFER: UInt32 = 0x10u32
@When[os != "macOS" && os != "iOS"]
const RT_SA_NODEFER: UInt32 = 0x4000_0000u32
@When[os == "macOS" || os == "iOS"]
const RT_SA_RESETHAND: UInt32 = 0x04u32
@When[os != "macOS" && os != "iOS"]
const RT_SA_RESETHAND: UInt32 = 0x8000_0000u32

public const RT_SIG_CHAIN_NONE: Int32 = 0i32
public const RT_SIG_CHAIN_IGNORED: Int32 = 1i32
public const RT_SIG_CHAIN_CALL: Int32 = 2i32
public const RT_SIG_CHAIN_SIGINFO: Int32 = 4i32
public const RT_SIG_CHAIN_RESET: Int32 = 8i32

// Mutator::SaferegionState / SuspensionType / ParkPreparation; locked in Mutator.h.
public const RT_MUT_SAFE_TRUE: UInt32 = 0x17161514u32
public const RT_MUT_SAFE_FALSE: UInt32 = 0x03020100u32
const RT_MUT_SUSPEND_SYNC: UInt32 = 2u32
const RT_MUT_SUSPEND_EXIT: UInt32 = 4u32
public const RT_MUT_ACT_NONE: Int32 = 0i32
public const RT_MUT_ACT_SYNC: Int32 = 1i32
public const RT_MUT_ACT_PREEMPT: Int32 = 2i32
public const RT_MUT_ACT_EXIT: Int32 = 3i32


// Which path `SignalStack::Handler` takes: chain first, platform step, or dispatcher.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigRoute(signal: Int32): Int32 {
    if (signal == RT_SIGPIPE || signal == RT_SIGXFSZ) {
        return RT_SIG_ROUTE_CHAIN
    }
    if (signal == RT_SIGSEGV || signal == RT_SIGBUS || signal == RT_SIGFPE ||
        signal == RT_SIGILL || signal == RT_SIGABRT || signal == RT_SIGTRAP) {
        return RT_SIG_ROUTE_PLATFORM
    }
    return RT_SIG_ROUTE_NOTIFY
}

// Count one pending `signal` in the `std::atomic<int>` table. The caller posts the semaphore.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigPendingAdd(table: UInt64, signal: Int32): UInt64 {
    if (table == 0u64 || signal <= 0i32 || signal >= RT_SIG_PENDING_CAP) {
        return 0u64
    }
    return UInt64(atomicFetchAddU32(liveU32Ptr(table + UInt64(signal) * 4u64), 1u32))
}

// Consume one pending signal in 1..=last, lowest number first; -1 when none is pending.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigPendingTake(table: UInt64, last: Int32): Int32 {
    if (table == 0u64 || last <= 0i32 || last >= RT_SIG_PENDING_CAP) {
        return -1i32
    }
    var signal: Int32 = 1i32
    while (signal <= last) {
        let slot = liveU32Ptr(table + UInt64(signal) * 4u64)
        let pending = atomicLoadAcquireU32(slot)
        if (pending != 0u32 && pending < 0x8000_0000u32 &&
            atomicCasBoolU32(slot, pending, pending - 1u32)) {
            return signal
        }
        signal = signal + 1i32
    }
    return -1i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSigSetClearBit(set: UInt64, signal: UInt64): Unit {
    if (signal == 0u64 || signal > 32u64) { return }
    let mask = 1u32 << UInt32(signal - 1u64)
    rawWriteU32(set, rawReadU32(set) & !mask)
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSigSetClearBit(set: UInt64, signal: UInt64): Unit {
    let bit = signal - 1u64
    let word = set + (bit >> 6u64) * 8u64
    rawWriteU64(word, rawReadU64(word) & !(1u64 << (bit & 63u64)))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSigSetAddBit(set: UInt64, signal: UInt64): Unit {
    if (signal == 0u64 || signal > 32u64) { return }
    let mask = 1u32 << UInt32(signal - 1u64)
    rawWriteU32(set, rawReadU32(set) | mask)
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSigSetAddBit(set: UInt64, signal: UInt64): Unit {
    let bit = signal - 1u64
    let word = set + (bit >> 6u64) * 8u64
    rawWriteU64(word, rawReadU64(word) | (1u64 << (bit & 63u64)))
}

// Drop every signal the runtime owns from a `sigset_t`. `marks` is the address of entry 0's
// mark byte and `stride` the entry size of the handler table.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigMaskDropMarked(set: UInt64, marks: UInt64, stride: UInt64, nsig: Int32): UInt64 {
    if (set == 0u64 || marks == 0u64 || stride == 0u64 || nsig <= 0i32 || nsig > 1024i32) {
        return 0u64
    }
    var signal: UInt64 = 1u64
    let end = UInt64(nsig)
    while (signal < end) {
        if (rawReadU8(marks + signal * stride) != 0u8) {
            rtSigSetClearBit(set, signal)
        }
        signal = signal + 1u64
    }
    return 0u64
}

// How to run a chained native handler (`RT_SIG_CHAIN_*` bits). When it is to be called and
// `SA_NODEFER` is clear, `signal` is added to the mask at `mask`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigChainPlan(handler: UInt64, flags: UInt32, signal: Int32, mask: UInt64): Int32 {
    if (handler == 0u64) {
        return RT_SIG_CHAIN_NONE
    }
    if (handler == 1u64) {
        return RT_SIG_CHAIN_IGNORED
    }
    if (signal <= 0i32 || signal >= RT_SIG_NSIG ||
        ((flags & RT_SA_NODEFER) == 0u32 && mask == 0u64)) {
        return RT_SIG_CHAIN_NONE
    }
    if ((flags & RT_SA_NODEFER) == 0u32) {
        rtSigSetAddBit(mask, UInt64(signal))
    }
    var plan: Int32 = RT_SIG_CHAIN_CALL
    if ((flags & RT_SA_SIGINFO) != 0u32) {
        plan = plan | RT_SIG_CHAIN_SIGINFO
    }
    if ((flags & RT_SA_RESETHAND) != 0u32) {
        plan = plan | RT_SIG_CHAIN_RESET
    }
    return plan
}

// Index of the first handler-table entry whose function is `fn`, or -1.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigHandlerFind(entries: UInt64, count: UInt64, stride: UInt64, fn: UInt64): Int64 {
    if (entries == 0u64 || stride == 0u64) {
        return -1i64
    }
    var i: UInt64 = 0u64
    while (i < count) {
        if (rawReadU64(entries + i * stride) == fn) {
            return Int64(i)
        }
        i = i + 1u64
    }
    return -1i64
}

// Index into `kSignalCodeNames` (SignalUtils.cpp) for a `si_code`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtSigCodeNameId(signal: Int32, code: Int32): Int32 {
    if (code == 0i32) {
        return 0i32
    }
    if (code == 128i32) {
        return 1i32
    }
    if (code < 0i32 && code >= -6i32) {
        return 1i32 - code
    }
    if (signal == RT_SIGSEGV) {
        return if (code >= 1i32 && code <= 4i32) { 7i32 + code } else { 12i32 }
    }
    if (signal == RT_SIGBUS) {
        return if (code >= 1i32 && code <= 5i32) { 12i32 + code } else { 18i32 }
    }
    if (signal == RT_SIGILL) {
        return if (code >= 1i32 && code <= 8i32) { 18i32 + code } else { 27i32 }
    }
    if (signal == RT_SIGFPE) {
        return if (code >= 1i32 && code <= 8i32) { 27i32 + code } else { 36i32 }
    }
    return if (signal == RT_SIGABRT) { 37i32 } else { 38i32 }
}

// Publish a saferegion state. Sequentially consistent: the suspension flag is read next.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutSetSaferegion(state: UInt64, value: UInt32): UInt64 {
    let _ = atomicExchangeU32(liveU32Ptr(state), value)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutInSaferegion(state: UInt64): Bool {
    return atomicLoadU32(liveU32Ptr(state), MEMORY_ORDER_SEQ_CST) != RT_MUT_SAFE_FALSE
}

// Leave protocol: handshake state unsafe, then the mutator state, then a full fence. The
// caller waits for an in-flight handshake afterwards.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutPublishLeave(handshake: UInt64, state: UInt64): UInt64 {
    atomicStoreReleaseU32(liveU32Ptr(handshake), 0u32)
    atomicStoreReleaseU32(liveU32Ptr(state), RT_MUT_SAFE_FALSE)
    atomicFenceSeqCst()
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutSuspendSet(flags: UInt64, request: UInt32): UInt64 {
    return UInt64(atomicFetchOrU32(liveU32Ptr(flags), request))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutSuspendClear(flags: UInt64, request: UInt32): UInt64 {
    return UInt64(atomicFetchAndU32(liveU32Ptr(flags), !request))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutSuspendLoad(flags: UInt64): UInt32 {
    return atomicLoadU32(liveU32Ptr(flags), MEMORY_ORDER_SEQ_CST)
}

// Next step of `HandleSuspensionRequest`: sync first, then preempt, then exit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutSuspendAction(flags: UInt32, preempt: Bool): Int32 {
    if ((flags & RT_MUT_SUSPEND_SYNC) != 0u32) {
        return RT_MUT_ACT_SYNC
    }
    if (preempt) {
        return RT_MUT_ACT_PREEMPT
    }
    if ((flags & RT_MUT_SUSPEND_EXIT) != 0u32) {
        return RT_MUT_ACT_EXIT
    }
    return RT_MUT_ACT_NONE
}

// `ParkPreparation` after `PreparedToPark`: 1 outer safe, 2 entered safe, 3 published top.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutParkNext(inSafe: Bool, hasAnchor: Bool): Int32 {
    if (inSafe) {
        return 1i32
    }
    return if (hasAnchor) { 2i32 } else { 3i32 }
}

// Whether a return poll at `poll` must process the watermark ending at `boundary`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutWatermarkNeedsPoll(started: Bool, boundary: UInt64, poll: UInt64, pollBit: UInt64): Bool {
    if (!started) {
        return true
    }
    if (boundary == 0u64) {
        return false
    }
    return (poll & pollBit) == 0u64 && poll > boundary
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutEnumYoungSet(field: UInt64, young: Bool): UInt64 {
    atomicStoreReleaseU32(liveU32Ptr(field), if (young) { 1u32 } else { 0u32 })
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMutEnumYoungGet(field: UInt64): Bool {
    return atomicLoadAcquireU32(liveU32Ptr(field)) != 0u32
}

// Reader slot of a carrier; `slotMask` is the power-of-two slot count minus one.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMgrReaderSlot(tls: UInt64, slotMask: UInt64): UInt64 {
    return ((tls >> 6u64) ^ (tls >> 12u64) ^ (tls >> 22u64)) & slotMask
}

// Whether any management reader is published, in a slot or in the overflow count.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtMgrReadersActive(overflow: UInt64, slots: UInt64, count: UInt64, stride: UInt64): Bool {
    let ov = liveU64Ptr(overflow)
    if (atomicLoadU64(ov, MEMORY_ORDER_SEQ_CST) != 0u64) {
        return true
    }
    var i: UInt64 = 0u64
    while (i < count) {
        let owner = liveU64Ptr(slots + i * stride)
        if (atomicLoadU64(owner, MEMORY_ORDER_SEQ_CST) != 0u64) {
            return true
        }
        i = i + 1u64
    }
    return false
}
