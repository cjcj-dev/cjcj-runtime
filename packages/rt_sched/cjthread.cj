// CJThread Control Block, L17 256 KiB StableStack Retain Policy, Lock-Free
// Processor Carrier Cache, and Minimal Layer-0 `rt_asm` Context-Switch Boundary
// (`cjcj-runtime/packages/rt_sched/cjthread.cj`).
//
// Source & ABI Anchors:
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/cjthread.h:72-202`
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/gas/offset_macro.h:11-34`
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/gas/x86/x86_64/cjthread_context.h:19-77`
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/gas/arm/arm64/cjthread_context.h:11-73`
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/src/cjthread.cpp:121-153, 642-833, 2298-2441`
//   (L17 256 KiB `StableStack` retain cache + HotSpot `stackOverflow.cpp:150-246`
//   `stackGuardExpand`/`stackGuardRecover` state machine + frozen reserved-size latch).
// - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/processor.h:66-135`
//   & `processor.cpp:166-182, 805-831` (`recent` + `spare[3]` lock-free carrier
//   recycle + `cjthreadNext` priority LIFO handoff slot).
// - `wt_007_llvm_linkorder/llvm/include/llvm/CodeGen/CangjieRuntimeLayout.h:7-9`
//   (`ThreadIdX86Offset = 336 = 0x150`, `ThreadIdAArch64Offset = 456 = 0x1c8`,
//   `ThreadIdWindowsX86Offset = 536 = 0x218`).
// - `wt_007_rt_int/runtime/src/Mutator/ThreadLocal.h:30-99` (`ThreadLocalData` ABI).

package rt_sched

// ---------------------------------------------------------------------------
// 1. Compiler & Assembly ABI Constants (Verified Truth Table, `DESIGN.md` §2.3)
// ---------------------------------------------------------------------------

// `ThreadLocalData` byte offsets (`ThreadLocal.h:30-99`, `%r15` on x86_64, `x28` on AArch64).
public const TLD_BUFFER_OFFSET: Int64 = 0
public const TLD_MUTATOR_OFFSET: Int64 = 8
public const TLD_CJTHREAD_OFFSET: Int64 = 16
public const TLD_SCHEDULE_OFFSET: Int64 = 24
public const TLD_PREEMPT_FLAG_OFFSET: Int64 = 32
public const TLD_PROTECT_ADDR_OFFSET: Int64 = 40
public const TLD_POLLING_WORD_OFFSET: Int64 = 48
public const TLD_TID_OFFSET: Int64 = 56
public const TLD_FOREIGN_CJTHREAD_OFFSET: Int64 = 64
public const TLD_GCDATA_OFFSET: Int64 = 96

// `CJThread` & `Thread` assembly offsets (`offset_macro.h:12-21`, `CangjieRuntimeLayout.h:7-9`).
public const CJTHREAD_THREAD_OFFSET: Int64 = 0x10
public const CJTHREAD_CONTEXT_OFFSET: Int64 = 0x18
public const THREAD_CJTHREAD_OFFSET: Int64 = 0x10
public const THREAD_CJTHREAD0_OFFSET: Int64 = 0x18

public const CJTHREAD_ID_OFFSET_X86_64: Int64 = 0x150       // 336 (`X86MCInstLower.cpp:3719`)
public const CJTHREAD_ID_OFFSET_AARCH64: Int64 = 0x1c8      // 456 (`AArch64AsmPrinter.cpp:2249`)
public const CJTHREAD_ID_OFFSET_WIN_X86_64: Int64 = 0x218   // 536

// Stack sizing & L17 `StableStack` retain policy (`cjthread.cpp:647`, `schedule.h:363`, `schedule_impl.h:32-42`).
public const STABLE_STACK_RETAIN_LIMIT: UInt64 = 256 * 1024       // 256 KiB retained across carrier reuse
public const COSTACK_SIZE_DEFAULT_LINUX_X64: UInt64 = 128 * 1024  // 128 KiB default coStackSize on Linux x86_64
public const COSTACK_SIZE_DEFAULT_GENERIC: UInt64 = 64 * 1024     // 64 KiB generic default
public const CJTHREAD_MAX_STACK_SIZE: UInt64 = 1073741824         // 1 GiB contiguous VA reservation
public const STACK_DEFAULT_RESERVED: UInt64 = 4096                // 4 KiB overflow reserved zone
public const CJTHREAD_STACK_ALIGN: UInt64 = 16
public const STACK_RESERVATION_SLAB_SLOTS: UInt64 = 16
public const CJTHREAD_UNASSIGNED_ID: UInt64 = 0xFFFFFFFFFFFFFFFF

// `CJThreadState` lifecycle values (`cjthread.cpp:403, 900, 2032, 2203`).
public const CJTHREAD_STATE_IDLE: UInt32 = 0
public const CJTHREAD_STATE_READY: UInt32 = 1
public const CJTHREAD_STATE_RUNNING: UInt32 = 2
public const CJTHREAD_STATE_PENDING: UInt32 = 3
public const CJTHREAD_STATE_SYSCALL: UInt32 = 4

// ---------------------------------------------------------------------------
// 2. Minimal Layer-0 `rt_asm` Context-Switch Stub ABI (~100 LOC `.S` per arch)
//    Full specification in `context_switch_abi.md`.
// ---------------------------------------------------------------------------

@FastNative
foreign func CJThreadMcall(fn: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>): Unit

@FastNative
foreign func CJThreadMcallNosave(fn: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>): Unit

@FastNative
foreign func CJThreadExecute(nextCJThread: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>): Unit

@FastNative
foreign func CJThreadContextInit(
    context: CPointer<Unit>,
    fn: CPointer<Unit>,
    stackBaseAddr: CPointer<UInt8>
): Unit

@FastNative
foreign func CJThreadContextGet(context: CPointer<Unit>): Unit

@FastNative
foreign func CJThreadContextSet(context: CPointer<Unit>): Unit

// ---------------------------------------------------------------------------
// 3. Target Context & Carrier Control Block `@C` Value Layouts
// ---------------------------------------------------------------------------

// SysV x86_64 `CJThreadContext` (`0x48` = 72 bytes; `x86_64/cjthread_context.h:33-43`).
@C
public struct CJThreadContextX86_64 {
    public var rsp: UInt64 = 0     // +0x00
    public var rbp: UInt64 = 0     // +0x08
    public var rbx: UInt64 = 0     // +0x10
    public var rip: UInt64 = 0     // +0x18
    public var r12: UInt64 = 0     // +0x20
    public var r13: UInt64 = 0     // +0x28
    public var r14: UInt64 = 0     // +0x30
    public var r15: UInt64 = 0     // +0x38
    public var mxcsr: UInt32 = 0x1F80 // +0x40
    public var fpuCw: UInt16 = 0x037F // +0x44
    public var pad0: UInt16 = 0    // +0x46
}

// AArch64 `CJThreadContext` (`0xC0` = 192 bytes; `arm64/cjthread_context.h:20-56`).
@C
public struct CJThreadContextAArch64 {
    public var x18: UInt64 = 0     // +0x00
    public var x19: UInt64 = 0     // +0x08
    public var x20: UInt64 = 0     // +0x10
    public var x21: UInt64 = 0     // +0x18
    public var x22: UInt64 = 0     // +0x20
    public var x23: UInt64 = 0     // +0x28
    public var x24: UInt64 = 0     // +0x30
    public var x25: UInt64 = 0     // +0x38
    public var x26: UInt64 = 0     // +0x40
    public var x27: UInt64 = 0     // +0x48
    public var x28: UInt64 = 0     // +0x50
    public var x29Fp: UInt64 = 0   // +0x58
    public var x30Lr: UInt64 = 0   // +0x60
    public var pc: UInt64 = 0      // +0x68
    public var sp: UInt64 = 0      // +0x70
    public var d8: UInt64 = 0      // +0x78
    public var d9: UInt64 = 0      // +0x80
    public var d10: UInt64 = 0     // +0x88
    public var d11: UInt64 = 0     // +0x90
    public var d12: UInt64 = 0     // +0x98
    public var d13: UInt64 = 0     // +0xA0
    public var d14: UInt64 = 0     // +0xA8
    public var d15: UInt64 = 0     // +0xB0
    public var fpcr: UInt32 = 0    // +0xB8
    public var pad0: UInt32 = 0    // +0xBC
}

// `CJThreadStack` (`0x60` = 96 bytes; `cjthread.h:72-106, 177-181`).
@C
public struct CJThreadStack {
    public var protectAddr: UInt64 = 0            // +0x00 (0 if unprotected)
    public var totalSize: UInt64 = 0              // +0x08 (stackSize + optional guard page)
    public var stackTopAddr: UInt64 = 0           // +0x10 (committed low bound)
    public var stackGuard: UInt64 = 0             // +0x18 (`stackTopAddr + reserved`, or `stackTopAddr` if expanded)
    public var stackBaseAddr: UInt64 = 0          // +0x20 (reservation high bound, open interval)
    public var stackSize: UInt64 = 0              // +0x28 (currently committed RW bytes)
    public var cjthreadStackBaseAddr: UInt64 = 0  // +0x30 (16B-aligned initial SP base)
    public var stackReservation: UInt64 = 0       // +0x38 (L17 `StableStack` 1 GiB + page base)
    public var stackReservationSize: UInt64 = 0   // +0x40
    public var stackInitialSize: UInt64 = 0       // +0x48
    public var stackSlab: UInt64 = 0              // +0x50 (`StackReservationSlab*`)
    public var stackGrowCnt: UInt32 = 0           // +0x58 (`0` = grow enabled, `>0` = pinned)
    public var stackGuardExpanded: UInt32 = 0     // +0x5C (`0` = enabled, `1` = expanded into reserved zone)
}

// OS Thread M-carrier header matching `CJThreadRebind` assembly offsets (`thread.h:52-62`):
// `cjthread @ +0x10`, `cjthread0 @ +0x18`.
@C
public struct CarrierThreadABI {
    public var linkPrev: UInt64 = 0      // +0x00
    public var linkNext: UInt64 = 0      // +0x08
    public var cjthread: UInt64 = 0      // +0x10 (`THREAD_CJTHREAD_OFFSET`)
    public var cjthread0: UInt64 = 0     // +0x18 (`THREAD_CJTHREAD0_OFFSET`)
    public var processor: UInt64 = 0     // +0x20
    public var boundCJThread: UInt64 = 0 // +0x28
}

// Linux x86_64 ABI-exact `CJThreadControlBlock` (`cjthread.h:138-202`, `CangjieRuntimeLayout.h:9`):
// - `thread`  at `+0x10` (16)  -> consumed by `CJThreadRebind` in `cjthread_context.S`
// - `context` at `+0x18` (24)  -> consumed by `ContextSave`/`ContextResume` in `cjthread_context.S`
// - `id`      at `+0x150` (336) -> consumed by LLVM `X86MCInstLower.cpp:3719` lock fast paths!
@C
public struct CJThreadControlBlock {
    public var schdPrev: UInt64 = 0                      // +0x00
    public var schdNext: UInt64 = 0                      // +0x08
    public var thread: UInt64 = 0                        // +0x10 (`CJTHREAD_THREAD_OFFSET`)
    public var context: CJThreadContextX86_64 = CJThreadContextX86_64() // +0x18..+0x60 (`CJTHREAD_CONTEXT_OFFSET`)
    public var state: UInt32 = CJTHREAD_STATE_IDLE       // +0x60 (atomic)
    public var argSize: UInt32 = 0                       // +0x64
    public var mutator: UInt64 = 0                       // +0x68 (`Mutator*`)
    public var schedule: UInt64 = 0                      // +0x70 (`Schedule*`)
    public var allPrev: UInt64 = 0                       // +0x78
    public var allNext: UInt64 = 0                       // +0x80
    public var stack: CJThreadStack = CJThreadStack()    // +0x88..+0xE8 (96B)
    public var entryFunc: UInt64 = 0                     // +0xE8
    public var argStart: UInt64 = 0                      // +0xF0
    public var boundThread: UInt64 = 0                   // +0xF8
    public var parkedMutator: UInt64 = 0                 // +0x100 (cached detached `Mutator*`)
    public var pollOwner: UInt64 = 0                     // +0x108 (`Processor*` netpoll affinity)
    public var uncoloredRootColor: UInt64 = 0            // +0x110 (atomic release)
    public var preemptOffCnt: UInt32 = 0                 // +0x118
    public var flags: UInt32 = 0                         // +0x11C (bit0=isCJThread0, bit1=awaitingFirstDispatch)
    public var localSlot0: UInt64 = 0                    // +0x120
    public var localSlot1: UInt64 = 0                    // +0x128
    public var localSlot2: UInt64 = 0                    // +0x130
    public var localSlot3: UInt64 = 0                    // +0x138
    public var localSlot4: UInt64 = 0                    // +0x140
    public var localSlot5: UInt64 = 0                    // +0x148
    public var id: UInt64 = CJTHREAD_UNASSIGNED_ID       // +0x150 (336 == `ThreadIdX86Offset`)
}

public const CJTHREAD_FLAG_IS_THREAD0: UInt32 = 1
public const CJTHREAD_FLAG_AWAITING_FIRST_DISPATCH: UInt32 = 2

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func alignDownU64(addr: UInt64, align: UInt64): UInt64 {
    return addr & !(align - 1)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func alignUpU64(addr: UInt64, align: UInt64): UInt64 {
    return (addr + (align - 1)) & !(align - 1)
}

// ---------------------------------------------------------------------------
// 4. Atomic Reserved-Size Freeze Latch (`cjthread.cpp:121-153, 2298-2337`)
// ---------------------------------------------------------------------------

@C
public struct ReservedSizeLatch {
    public var stateWord: UInt64 = STACK_DEFAULT_RESERVED << 1
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func reservedLatchInit(latch: CPointer<ReservedSizeLatch>, defaultBytes: UInt64): Unit {
    unsafe {
        let wordPtr = CPointer<UInt64>(latch)
        atomicStoreU64(wordPtr, defaultBytes << 1, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func reservedLatchTrySet(latch: CPointer<ReservedSizeLatch>, newBytes: UInt64): Bool {
    if (newBytes < STACK_DEFAULT_RESERVED || newBytes > (0xFFFFFFFFFFFFFFFF_u64 >> 1)) {
        return false
    }
    let wordPtr = CPointer<UInt64>(latch)
    var cur = atomicLoadU64(wordPtr, MEMORY_ORDER_ACQUIRE)
    while (true) {
        if ((cur & 1) != 0) {
            return false
        }
        let prev = atomicCasValU64(wordPtr, cur, newBytes << 1)
        if (prev == cur) {
            return true
        }
        cur = prev
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func reservedLatchFreeze(latch: CPointer<ReservedSizeLatch>): UInt64 {
    let wordPtr = CPointer<UInt64>(latch)
    var cur = atomicLoadU64(wordPtr, MEMORY_ORDER_ACQUIRE)
    while ((cur & 1) == 0) {
        let desired = cur | 1
        let prev = atomicCasValU64(wordPtr, cur, desired)
        if (prev == cur) {
            cur = desired
        } else {
            cur = prev
        }
    }
    return cur >> 1
}

// ---------------------------------------------------------------------------
// 5. L17 256 KiB `StableStack` Retain, In-Place Grow, and HotSpot Guard State
//    Machine (`cjthread.cpp:642-833, 2341-2441`, HotSpot `stackOverflow.cpp:150-246`)
// ---------------------------------------------------------------------------

public const STACK_RESET_OK_NO_SHRINK: Int32 = 0
public const STACK_RESET_NEEDS_SHRINK: Int32 = 1
public const STACK_RESET_CORRUPT_BIRTH_GUARD: Int32 = -1

@C
public struct StableStackResetPlan {
    public var status: Int32 = STACK_RESET_OK_NO_SHRINK
    public var pad0: Int32 = 0
    public var releaseAddr: UInt64 = 0
    public var releaseBytes: UInt64 = 0
    public var newTopAddr: UInt64 = 0
    public var newStackSize: UInt64 = 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func stableStackRetainTarget(initialSize: UInt64, pageSize: UInt64): UInt64 {
    let alignedLimit = alignDownU64(STABLE_STACK_RETAIN_LIMIT, pageSize)
    let target = if (initialSize > alignedLimit) { initialSize } else { alignedLimit }
    return if (target > CJTHREAD_MAX_STACK_SIZE) { CJTHREAD_MAX_STACK_SIZE } else { target }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stableStackInit(
    stack: CPointer<CJThreadStack>,
    reservationBase: UInt64,
    reservationLen: UInt64,
    initialSize: UInt64,
    pageSize: UInt64,
    protectPage: Bool,
    stackGrow: Bool,
    latch: CPointer<ReservedSizeLatch>
): Bool {
    if (stack.isNull() || pageSize == 0 || !dequeIsPowerOfTwo(pageSize)) {
        return false
    }
    if (initialSize == 0 || initialSize > CJTHREAD_MAX_STACK_SIZE || (initialSize & (pageSize - 1)) != 0) {
        return false
    }
    if (reservationLen < initialSize + (if (protectPage) { pageSize } else { 0u64 })) {
        return false
    }
    let reserved = reservedLatchFreeze(latch)
    if (initialSize <= reserved) {
        return false
    }
    let highBase = reservationBase + reservationLen
    let top = highBase - initialSize
    unsafe {
        var st = CJThreadStack()
        st.stackReservation = reservationBase
        st.stackReservationSize = reservationLen
        st.stackInitialSize = initialSize
        st.stackTopAddr = top
        st.stackBaseAddr = highBase
        st.stackSize = initialSize
        st.totalSize = initialSize + (if (protectPage) { pageSize } else { 0u64 })
        st.protectAddr = if (protectPage) { top - pageSize } else { 0u64 }
        st.stackGuard = top + reserved
        st.cjthreadStackBaseAddr = alignDownU64(highBase, CJTHREAD_STACK_ALIGN)
        st.stackGrowCnt = if (stackGrow) { 0 } else { 1 }
        st.stackGuardExpanded = 0
        stack.write(st)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stableStackPlanReset(
    stack: CPointer<CJThreadStack>,
    pageSize: UInt64,
    latch: CPointer<ReservedSizeLatch>
): StableStackResetPlan {
    var plan = StableStackResetPlan()
    unsafe {
        var st = stack.read()
        if (st.stackTopAddr == 0) {
            return plan
        }
        let reserved = reservedLatchFreeze(latch)
        let birthGuard = st.stackTopAddr + reserved
        if (st.stackGuard != birthGuard) {
            plan.status = STACK_RESET_CORRUPT_BIRTH_GUARD
            return plan
        }
        st.stackGuardExpanded = 0
        stack.write(st)

        if (st.stackReservation == 0) {
            return plan
        }
        let retain = stableStackRetainTarget(st.stackInitialSize, pageSize)
        if (st.stackSize <= retain) {
            plan.status = STACK_RESET_OK_NO_SHRINK
            plan.newTopAddr = st.stackTopAddr
            plan.newStackSize = st.stackSize
            return plan
        }
        let newTop = st.stackBaseAddr - retain
        plan.status = STACK_RESET_NEEDS_SHRINK
        plan.releaseAddr = st.stackTopAddr
        plan.releaseBytes = newTop - st.stackTopAddr
        plan.newTopAddr = newTop
        plan.newStackSize = retain
        return plan
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stableStackCommitReset(
    stack: CPointer<CJThreadStack>,
    plan: StableStackResetPlan,
    pageSize: UInt64,
    latch: CPointer<ReservedSizeLatch>
): Bool {
    if (plan.status == STACK_RESET_CORRUPT_BIRTH_GUARD) {
        return false
    }
    if (plan.status == STACK_RESET_OK_NO_SHRINK) {
        return true
    }
    let reserved = reservedLatchFreeze(latch)
    unsafe {
        var st = stack.read()
        let protect = st.protectAddr != 0
        st.stackTopAddr = plan.newTopAddr
        st.stackSize = plan.newStackSize
        st.totalSize = plan.newStackSize + (if (protect) { pageSize } else { 0u64 })
        st.protectAddr = if (protect) { plan.newTopAddr - pageSize } else { 0u64 }
        st.stackGuard = plan.newTopAddr + reserved
        st.stackGuardExpanded = 0
        stack.write(st)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stableStackCommitGrow(
    stack: CPointer<CJThreadStack>,
    newSize: UInt64,
    pageSize: UInt64,
    latch: CPointer<ReservedSizeLatch>,
    tlsProtectAddrSlot: CPointer<UInt64>
): Bool {
    if (stack.isNull() || pageSize == 0 || !dequeIsPowerOfTwo(pageSize) || (newSize & (pageSize - 1)) != 0) {
        return false
    }
    unsafe {
        var st = stack.read()
        if (st.stackReservation == 0 || st.stackGrowCnt != 0) {
            return false
        }
        if (newSize <= st.stackSize || newSize > CJTHREAD_MAX_STACK_SIZE) {
            return false
        }
        let protect = st.protectAddr != 0
        let requiredBytes = newSize + (if (protect) { pageSize } else { 0u64 })
        if (requiredBytes > st.stackReservationSize) {
            return false
        }
        let reserved = reservedLatchFreeze(latch)
        let newTop = st.stackBaseAddr - newSize
        st.stackTopAddr = newTop
        st.stackSize = newSize
        st.totalSize = requiredBytes
        st.protectAddr = if (protect) { newTop - pageSize } else { 0u64 }
        st.stackGuard = newTop + (if (st.stackGuardExpanded != 0) { 0u64 } else { reserved })
        stack.write(st)
        if (tlsProtectAddrSlot.isNotNull()) {
            atomicStoreU64(tlsProtectAddrSlot, st.stackGuard, MEMORY_ORDER_RELEASE)
        }
        return true
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stackGuardExpand(
    stack: CPointer<CJThreadStack>,
    latch: CPointer<ReservedSizeLatch>,
    tlsProtectAddrSlot: CPointer<UInt64>
): Bool {
    unsafe {
        var st = stack.read()
        if (st.stackTopAddr == 0) {
            return false
        }
        if (st.stackGuardExpanded != 0) {
            return true
        }
        let reserved = reservedLatchFreeze(latch)
        if (st.stackGuard < st.stackTopAddr + reserved) {
            return false
        }
        let expanded = st.stackGuard - reserved
        st.stackGuard = expanded
        st.stackGuardExpanded = 1
        stack.write(st)
        if (tlsProtectAddrSlot.isNotNull()) {
            atomicStoreU64(tlsProtectAddrSlot, expanded, MEMORY_ORDER_RELEASE)
        }
        return true
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stackGuardRecover(
    stack: CPointer<CJThreadStack>,
    currentSp: UInt64,
    latch: CPointer<ReservedSizeLatch>,
    tlsProtectAddrSlot: CPointer<UInt64>
): Bool {
    unsafe {
        var st = stack.read()
        if (st.stackTopAddr == 0) {
            return false
        }
        if (st.stackGuardExpanded == 0) {
            return true
        }
        let reserved = reservedLatchFreeze(latch)
        let reguarded = st.stackGuard + reserved
        if (currentSp >= st.stackTopAddr && currentSp < st.stackTopAddr + st.stackSize) {
            if (currentSp <= reguarded) {
                return false
            }
        }
        st.stackGuard = reguarded
        st.stackGuardExpanded = 0
        stack.write(st)
        if (tlsProtectAddrSlot.isNotNull()) {
            atomicStoreU64(tlsProtectAddrSlot, reguarded, MEMORY_ORDER_RELEASE)
        }
        return true
    }
}

// ---------------------------------------------------------------------------
// 6. Lock-Free `ProcessorCarrierCache` (`recent` + `spare[3]`) and
//    `ProcessorRunQueue` (`cjthreadNext` priority slot + `WorkStealDeque`)
// ---------------------------------------------------------------------------

const CACHE_RECENT_OFFSET: Int64 = 0
const CACHE_SPARE0_OFFSET: Int64 = 8
const CACHE_SPARE_COUNT: Int64 = 3

@C
public struct ProcessorCarrierCache {
    public var recent: UInt64 = 0  // +0
    public var spare0: UInt64 = 0  // +8
    public var spare1: UInt64 = 0  // +16
    public var spare2: UInt64 = 0  // +24
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func carrierRecentPtr(c: CPointer<ProcessorCarrierCache>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(c) + CACHE_RECENT_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func carrierSparePtr(c: CPointer<ProcessorCarrierCache>, idx: Int64): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(c) + CACHE_SPARE0_OFFSET + idx * 8) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func carrierCachePutRetired(
    c: CPointer<ProcessorCarrierCache>,
    retiredAddr: UInt64
): UInt64 {
    if (retiredAddr == 0) {
        return 0
    }
    let displaced = atomicExchangeU64(carrierRecentPtr(c), retiredAddr)
    if (displaced != 0) {
        var i: Int64 = 0
        while (i < CACHE_SPARE_COUNT) {
            let slotPtr = carrierSparePtr(c, i)
            if (atomicCasBoolU64(slotPtr, 0u64, displaced)) {
                return 0
            }
            i = i + 1
        }
    }
    return displaced
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func carrierCacheTakeOwner(c: CPointer<ProcessorCarrierCache>): UInt64 {
    let recentPtr = carrierRecentPtr(c)
    if (atomicLoadU64(recentPtr, MEMORY_ORDER_RELAXED) != 0) {
        let hit = atomicExchangeU64(recentPtr, 0u64)
        if (hit != 0) {
            return hit
        }
    }
    var i: Int64 = 0
    while (i < CACHE_SPARE_COUNT) {
        let slotPtr = carrierSparePtr(c, i)
        if (atomicLoadU64(slotPtr, MEMORY_ORDER_RELAXED) != 0) {
            let hit = atomicExchangeU64(slotPtr, 0u64)
            if (hit != 0) {
                return hit
            }
        }
        i = i + 1
    }
    return 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func carrierCacheStealColdSpare(c: CPointer<ProcessorCarrierCache>): UInt64 {
    var i: Int64 = CACHE_SPARE_COUNT - 1
    while (i >= 0) {
        let slotPtr = carrierSparePtr(c, i)
        if (atomicLoadU64(slotPtr, MEMORY_ORDER_RELAXED) != 0) {
            let hit = atomicExchangeU64(slotPtr, 0u64)
            if (hit != 0) {
                return hit
            }
        }
        i = i - 1
    }
    return 0
}

const PRUNQ_NEXT_OFFSET: Int64 = 0
const PRUNQ_HANDOFFS_OFFSET: Int64 = 8
const PRUNQ_DEQUE_OFFSET: Int64 = 128

@C
public struct ProcessorRunQueue {
    public var cjthreadNext: UInt64 = 0    // +0
    public var localHandoffs: UInt64 = 0   // +8
    public var schedCnt: UInt64 = 0        // +16
    public var pad0_3: UInt64 = 0
    public var pad0_4: UInt64 = 0
    public var pad0_5: UInt64 = 0
    public var pad0_6: UInt64 = 0
    public var pad0_7: UInt64 = 0
    public var pad0_8: UInt64 = 0
    public var pad0_9: UInt64 = 0
    public var pad0_10: UInt64 = 0
    public var pad0_11: UInt64 = 0
    public var pad0_12: UInt64 = 0
    public var pad0_13: UInt64 = 0
    public var pad0_14: UInt64 = 0
    public var pad0_15: UInt64 = 0
    public var deque: WorkStealDeque = WorkStealDeque() // +128 (384B)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func prunqNextPtr(rq: CPointer<ProcessorRunQueue>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(rq) + PRUNQ_NEXT_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func prunqHandoffsPtr(rq: CPointer<ProcessorRunQueue>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(rq) + PRUNQ_HANDOFFS_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func prunqDequePtr(rq: CPointer<ProcessorRunQueue>): CPointer<WorkStealDeque> {
    unsafe { return CPointer<WorkStealDeque>(CPointer<UInt8>(rq) + PRUNQ_DEQUE_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func processorRunQueueInit(
    rq: CPointer<ProcessorRunQueue>,
    backingBuf: CPointer<UInt64>,
    capacity: UInt64
): Bool {
    if (rq.isNull()) {
        return false
    }
    unsafe {
        rq.write(ProcessorRunQueue())
        return dequeInit(prunqDequePtr(rq), backingBuf, capacity)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func processorEnqueueLocal(
    rq: CPointer<ProcessorRunQueue>,
    taskAddr: UInt64,
    isResched: Bool
): UInt64 {
    var toPush = taskAddr
    if (!isResched) {
        toPush = atomicExchangeU64(prunqNextPtr(rq), taskAddr)
        if (toPush == 0) {
            return 0
        }
    }
    if (pushBottom(prunqDequePtr(rq), toPush)) {
        return 0
    }
    return toPush
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func processorPopLocal(rq: CPointer<ProcessorRunQueue>): UInt64 {
    let nextPtr = prunqNextPtr(rq)
    if (atomicLoadU64(nextPtr, MEMORY_ORDER_RELAXED) != 0) {
        let hit = atomicExchangeU64(nextPtr, 0u64)
        if (hit != 0) {
            let hPtr = prunqHandoffsPtr(rq)
            let prev = atomicLoadU64(hPtr, MEMORY_ORDER_RELAXED)
            atomicStoreU64(hPtr, prev + 1, MEMORY_ORDER_RELAXED)
            return hit
        }
    }
    let pr = popBottom(prunqDequePtr(rq))
    if (pr.ok) {
        return pr.item
    }
    return 0
}
