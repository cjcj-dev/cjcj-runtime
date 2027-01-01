// Live Pure-Cangjie POSIX Signal Stack, Async-Signal-Safe Pending Queue,
// Signal Dispatch Thread & `sigaction`/`signal`/`sigprocmask` Interposition
// (`rt_sched/signal_live.cj`).
//
// - Pending signal counters + futex semaphore are 100% async-signal-safe (atomic
//   CAS + Linux `SYS_futex(FUTEX_WAKE_PRIVATE)` — zero libc `sem_post`!).
// - Synchronous faults (`SIGSEGV`/`SIGBUS`/`SIGFPE`/`SIGILL`/`SIGABRT`/`SIGTRAP`)
//   route immediately to the platform handler hook (`SignalManager::HandlePlatformSignal`).
// - Asynchronous signals are queued for the runtime's native dispatch thread.

package rt_sched

import rt_asm.{asmCallFn3}
@When[os == "macOS" || os == "iOS"]
import rt_sys.sysThreadCreate
@When[os == "macOS" || os == "iOS"]
import rt_sys.{
    DARWIN_SIGBUS as SIG_BUS, DARWIN_SIGUSR2,
    DARWIN_SIG_BLOCK as SIG_BLOCK, DARWIN_SIG_UNBLOCK as SIG_UNBLOCK,
    DARWIN_SIG_SETMASK as SIG_SETMASK, DARWIN_SA_SIGINFO as SA_SIGINFO, DARWIN_SA_ONSTACK as SA_ONSTACK,
    DARWIN_SA_RESTART as SA_RESTART, DARWIN_SA_NODEFER as SA_NODEFER, DARWIN_SA_RESETHAND as SA_RESETHAND
}
import rt_sys.{
    sysFutexWaitRelNanos,
    sysFutexWakeAddr,
    sysGetPid,
    sysGetTid,
    sysRaise,
    sysUnblockSignal
}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemCopy,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicTryDecrementU32,
    atomicSaturatingIncrementU32
}

// =============================================================================
// 1. Signal constants and native ABI sizes
// =============================================================================

// SIGUSR1/2 (30/31) are asynchronous. SIGBUS (10) is a synchronous
// fault. Forward the original ucontext_t, whose mcontext is indirect at +48,
// to the platform hook. ZGC polls and stack guards use compiler stubs.
@When[os == "macOS" || os == "iOS"]
const SIG_NSIG = DARWIN_SIGUSR2 + 1i32
@When[os == "macOS" || os == "iOS"]
const SIGSET_BYTES = 4u64
@When[os == "macOS" || os == "iOS"]
const SIGACT_SIZE = 16u64
@When[os == "macOS" || os == "iOS"]
const SIGACT_OFF_FLAGS = 12u64
// Cangjie.h SignalAction has uint64_t scFlags aligned at +16.
@When[os == "macOS" || os == "iOS"]
const CJ_SIGACT_SIZE = 24u64
@When[os != "macOS" && os != "iOS"]
const SIGSET_BYTES = 128u64
@When[os != "macOS" && os != "iOS"]
const SIG_NSIG: Int32 = 65i32
const SIG_MAX_HANDLERS: UInt32 = 64u32
const SIG_MAX_HANDLERS_U64: UInt64 = 64u64

const SIG_ILL: Int32 = 4i32
const SIG_TRAP: Int32 = 5i32
const SIG_ABRT: Int32 = 6i32
@When[os != "macOS" && os != "iOS"]
const SIG_BUS: Int32 = 7i32
const SIG_FPE: Int32 = 8i32
const SIG_SEGV: Int32 = 11i32
const SIG_PIPE: Int32 = 13i32
const SIG_XFSZ: Int32 = 25i32

const SIG_DFL_VAL: UInt64 = 0u64
const SIG_IGN_VAL: UInt64 = 1u64
const SIG_ERR_VAL: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@When[os != "macOS" && os != "iOS"]
const SIG_BLOCK: Int32 = 0i32
@When[os != "macOS" && os != "iOS"]
const SIG_UNBLOCK: Int32 = 1i32
@When[os != "macOS" && os != "iOS"]
const SIG_SETMASK: Int32 = 2i32

@When[os != "macOS" && os != "iOS"]
const SA_SIGINFO: UInt32 = 4u32
@When[os != "macOS" && os != "iOS"]
const SA_ONSTACK: UInt32 = 0x08000000u32
@When[os != "macOS" && os != "iOS"]
const SA_RESTART: UInt32 = 0x10000000u32
@When[os != "macOS" && os != "iOS"]
const SA_NODEFER: UInt32 = 0x40000000u32
@When[os != "macOS" && os != "iOS"]
const SA_RESETHAND: UInt32 = 0x80000000u32

// glibc `struct sigaction` on Linux x86_64 & aarch64 = 152 bytes:
//   sa_handler / sa_sigaction @ +0 (8B)
//   sa_mask (sigset_t = 128B) @ +8 (128B)
//   sa_flags @ +136 (4B)
//   sa_restorer @ +144 (8B)
@When[os != "macOS" && os != "iOS"]
const SIGACT_SIZE: UInt64 = 152u64
const SIGACT_OFF_HANDLER: UInt64 = 0u64
const SIGACT_OFF_MASK: UInt64 = 8u64
@When[os != "macOS" && os != "iOS"]
const SIGACT_OFF_FLAGS: UInt64 = 136u64

// `struct SignalAction` in Cangjie.h = 144 bytes:
//   saSignalAction @ +0 (8B)
//   scMask (sigset_t = 128B) @ +8
//   scFlags @ +136 (4B)
@When[os != "macOS" && os != "iOS"]
const CJ_SIGACT_SIZE: UInt64 = 144u64
const CJ_SIGACT_OFF_FN: UInt64 = 0u64
const CJ_SIGACT_OFF_MASK: UInt64 = 8u64

// Per-signal `SignalSlot` (16 + 152 + SIG_MAX_HANDLERS * CJ_SIGACT_SIZE):
const SLOT_OFF_MARKED: UInt64 = 0u64         // UInt32 (0 or 1)
const SLOT_OFF_COUNT: UInt64 = 4u64          // UInt32 (handler stack depth <= SIG_MAX_HANDLERS)
const SLOT_OFF_ORIG_ACT: UInt64 = 8u64       // 152B struct sigaction
const SLOT_OFF_HANDLERS: UInt64 = 160u64     // SIG_MAX_HANDLERS * CJ_SIGACT_SIZE SignalAction array
const SLOT_STRIDE: UInt64 = 160u64 + SIG_MAX_HANDLERS_U64 * CJ_SIGACT_SIZE
const SIG_SNAP_BYTES: UInt64 = SIG_MAX_HANDLERS_U64 * CJ_SIGACT_SIZE

// =============================================================================
// 2. Global Signal State (Zero-Initialized `.bss`, Lock-Free Pending Array)
// =============================================================================

@C
public struct SignalPendingBuf {
    public var counts: VArray<UInt32, $66> = VArray<UInt32, $66>(repeat: 0u32)
}

public var g_sigPending: SignalPendingBuf = SignalPendingBuf()
public var g_sigSemWord: UInt32 = 0u32
public var g_sigHandlerLock: UInt32 = 0u32
public var g_sigSlotsPtr: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureSigSlots(): UInt64 {
    var ptr = g_sigSlotsPtr
    if (ptr != 0u64) { return ptr }
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    ptr = g_sigSlotsPtr
    if (ptr == 0u64) {
        // Reserve one trailing off-heap snapshot buffer for the single dispatch thread.
        ptr = schedCalloc(UInt64(SIG_NSIG) * SLOT_STRIDE + SIG_SNAP_BYTES)
        g_sigSlotsPtr = ptr
    }
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    return ptr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func sigSlotAddr(slots: UInt64, sig: Int32): UInt64 {
    return slots + UInt64(sig) * SLOT_STRIDE
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func fillSignalMask(addr: UInt64): Unit {
    var k = 0u64
    while (k < SIGSET_BYTES) {
        rawWriteU32(addr + k, 0xffff_ffffu32)
        k += 4u64
    }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetAddBit(setAddr: UInt64, sig: Int32): Unit {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return }
    let mask = 1u32 << UInt32(sig - 1i32)
    rawWriteU32(setAddr, rawReadU32(setAddr) | mask)
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetAddBit(setAddr: UInt64, sig: Int32): Unit {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return }
    let bit = UInt64(sig - 1i32)
    let wordIdx = bit >> 6u64
    let mask = 1u64 << (bit & 63u64)
    let wAddr = setAddr + wordIdx * 8u64
    rawWriteU64(wAddr, rawReadU64(wAddr) | mask)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetDelBit(setAddr: UInt64, sig: Int32): Unit {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return }
    let mask = 1u32 << UInt32(sig - 1i32)
    rawWriteU32(setAddr, rawReadU32(setAddr) & (!mask))
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetDelBit(setAddr: UInt64, sig: Int32): Unit {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return }
    let bit = UInt64(sig - 1i32)
    let wordIdx = bit >> 6u64
    let mask = 1u64 << (bit & 63u64)
    let wAddr = setAddr + wordIdx * 8u64
    rawWriteU64(wAddr, rawReadU64(wAddr) & (!mask))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetIsMember(setAddr: UInt64, sig: Int32): Bool {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return false }
    let mask = 1u32 << UInt32(sig - 1i32)
    return (rawReadU32(setAddr) & mask) != 0u32
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigSetIsMember(setAddr: UInt64, sig: Int32): Bool {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return false }
    let bit = UInt64(sig - 1i32)
    let wordIdx = bit >> 6u64
    let mask = 1u64 << (bit & 63u64)
    return (rawReadU64(setAddr + wordIdx * 8u64) & mask) != 0u64
}

// =============================================================================
// 3. Async-Signal-Safe Pending Queue & Chained Native Handler Execution
// =============================================================================

// iOS parks on striped pthread condition variables. Never take their
// mutexes from a signal handler. The dispatcher rechecks the atomic count.
@When[os == "iOS"]
const SIGNAL_WAIT_NS = 1000000u64
@When[os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalWake(_: UInt64): Unit {}
@When[os != "iOS"]
const SIGNAL_WAIT_NS = 0u64
@When[os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalWake(addr: UInt64): Unit { let _ = sysFutexWakeAddr(addr, 1i32) }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func notifyPendingSignal(sig: Int32): Unit {
    if (sig < 0i32 || sig > SIG_NSIG) { return }
    let base = UInt64(unsafe { CPointer<UInt8>(inout g_sigPending).toUIntNative() })
    let _ = atomicSaturatingIncrementU32(u64ToU32Ptr(base + UInt64(sig) * 4u64))
    let semAddr = UInt64(unsafe { CPointer<UInt8>(inout g_sigSemWord).toUIntNative() })
    let _ = atomicSaturatingIncrementU32(u64ToU32Ptr(semAddr))
    signalWake(semAddr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takePendingSignal(): Int32 {
    let base = UInt64(unsafe { CPointer<UInt8>(inout g_sigPending).toUIntNative() })
    var s: Int32 = 0i32
    while (s <= SIG_NSIG) {
        let p = u64ToU32Ptr(base + UInt64(s) * 4u64)
        if (atomicTryDecrementU32(p, memLdU32(p, MEMORY_ORDER_ACQUIRE))) {
            return s
        }
        s = s + 1i32
    }
    return -1i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func callChainedHandler(sig: Int32, siginfo: UInt64, uctx: UInt64): Bool {
    let slots = g_sigSlotsPtr
    if (slots == 0u64 || sig <= 0i32 || sig >= SIG_NSIG) { return false }
    let actAddr = sigSlotAddr(slots, sig) + SLOT_OFF_ORIG_ACT
    let handler = rawReadU64(actAddr + SIGACT_OFF_HANDLER)
    if (handler == SIG_DFL_VAL) { return false }
    if (handler == SIG_IGN_VAL) { return true }
    let flags = rawReadU32(actAddr + SIGACT_OFF_FLAGS)
    var mask: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    var prevMask: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let maskAddr = UInt64(unsafe { CPointer<UInt8>(inout mask).toUIntNative() })
    let prevAddr = UInt64(unsafe { CPointer<UInt8>(inout prevMask).toUIntNative() })
    rawMemCopy(maskAddr, actAddr + SIGACT_OFF_MASK, SIGSET_BYTES)
    if ((flags & UInt32(SA_NODEFER)) == 0u32) {
        sigSetAddBit(maskAddr, sig)
    }
    if ((flags & UInt32(SA_RESETHAND)) != 0u32) {
        rawWriteU64(actAddr + SIGACT_OFF_HANDLER, SIG_DFL_VAL)
    }
    sigOsSetMask(maskAddr, prevAddr)
    if ((flags & UInt32(SA_SIGINFO)) != 0u32) {
        let _ = asmCallFn3(handler, UInt64(sig), siginfo, uctx)
    } else {
        let _ = asmCallFn3(handler, UInt64(sig), 0u64, 0u64)
    }
    sigOsSetMask(prevAddr, 0u64)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func raiseDefaultAsSafe(sig: Int32): Unit {
    var dfl: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64)
    let dflAddr = UInt64(unsafe { CPointer<UInt8>(inout dfl).toUIntNative() })
    rawWriteU64(dflAddr + SIGACT_OFF_HANDLER, SIG_DFL_VAL)
    let _ = sigOsAction(sig, dflAddr, 0u64)
    let _ = sysRaise(sig)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSignalHandler(sig: Int32, siginfo: UInt64, uctx: UInt64): Unit {
    let savedErrno = rtHook(SCHED_HOOK_READ_ERRNO, 0u64, 0u64, 0u64, 0u64)
    var handled = false
    if (sig == SIG_PIPE || sig == SIG_XFSZ) {
        let _ = callChainedHandler(sig, siginfo, uctx)
        handled = true
    }
    if (!handled) {
        if (sig == SIG_SEGV || sig == SIG_BUS || sig == SIG_FPE ||
            sig == SIG_ILL || sig == SIG_ABRT || sig == SIG_TRAP) {
            handled = rtHook(SCHED_HOOK_SIG_HANDLE_PLATFORM, UInt64(sig), siginfo, uctx, 0u64) != 0u64
        } else {
            notifyPendingSignal(sig)
            handled = true
        }
    }
    if (!handled) {
        handled = callChainedHandler(sig, siginfo, uctx)
    }
    if (!handled) {
        let _ = rtHook(SCHED_HOOK_SIG_PRINT_STACK, UInt64(sig), siginfo, uctx, 0u64)
        raiseDefaultAsSafe(sig)
    }
    let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, savedErrno, 0u64, 0u64, 0u64)
}

// =============================================================================
// 4. Signal dispatch thread and OS action
// =============================================================================

// `SCHED_HOOK_SIG_LIBC_*` has no provider on Linux, so the calls go to libc.
// bionic lays out `struct sigaction` differently and stays on the hook.
@When[os == "Linux" && env != "android"]
foreign func sigaction(sig: Int32, act: CPointer<UInt8>, old: CPointer<UInt8>): Int32
@When[os == "Linux" && env != "android"]
foreign func pthread_sigmask(how: Int32, set: CPointer<UInt8>, old: CPointer<UInt8>): Int32
@When[os == "Linux"]
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32

@When[os == "Linux" && env != "android"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigOsAction(sig: Int32, act: UInt64, old: UInt64): Bool {
    return unsafe { sigaction(sig, u64ToU8Ptr(act), u64ToU8Ptr(old)) } == 0i32
}
@When[os != "Linux" || env == "android"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigOsAction(sig: Int32, act: UInt64, old: UInt64): Bool {
    return rtHook(SCHED_HOOK_SIG_LIBC_ACTION, UInt64(sig), act, old, 0u64) == 0u64
}

@When[os == "Linux" && env != "android"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigOsSetMask(mask: UInt64, old: UInt64): Unit {
    let _ = unsafe { pthread_sigmask(SIG_SETMASK, u64ToU8Ptr(mask), u64ToU8Ptr(old)) }
}
@When[os != "Linux" || env == "android"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sigOsSetMask(mask: UInt64, old: UInt64): Unit {
    let _ = rtHook(SCHED_HOOK_SIG_LIBC_PROCMASK, UInt64(SIG_SETMASK), mask, old, 0u64)
}

// Install the runtime trampoline for `sig`; `old` receives the previous action.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func installSignalTrampoline(sig: Int32, old: UInt64): Bool {
    var newAct: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64)
    let newAddr = UInt64(unsafe { CPointer<UInt8>(inout newAct).toUIntNative() })
    fillSignalMask(newAddr + SIGACT_OFF_MASK)
    let hFn: CFunc<(Int32, UInt64, UInt64) -> Unit> = schedTrampSignalHandler
    rawWriteU64(newAddr + SIGACT_OFF_HANDLER, UInt64(CPointer<Unit>(hFn).toUIntNative()))
    rawWriteU32(newAddr + SIGACT_OFF_FLAGS, UInt32(SA_RESTART | SA_SIGINFO | SA_ONSTACK))
    return sigOsAction(sig, newAddr, old)
}

var g_sigThreadStarted: UInt32 = 0u32

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spawnSignalThread(): Bool {
    var id = 0u64
    return unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, schedSignalThreadMain, 0u64) } == 0i32
}
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spawnSignalThread(): Bool {
    var id = 0u64
    return sysThreadCreate(unsafe { CPointer<UInt64>(inout id) }, 2u64 * 1024u64 * 1024u64,
        UInt64(CPointer<Unit>(schedSignalThreadMain).toUIntNative()), 0u64).isOk()
}
@When[os != "Linux" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spawnSignalThread(): Bool { return true }

// Start the dispatch thread and install the action for an unmarked slot.
// The caller holds g_sigHandlerLock, which the trampoline never takes.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func markSignalLocked(sig: Int32, slot: UInt64): Bool {
    if (rawReadU32(slot + SLOT_OFF_MARKED) != 0u32) { return true }
    // The thread must exist first: the action swallows the default disposition.
    if (g_sigThreadStarted == 0u32) {
        if (!spawnSignalThread()) { return false }
        g_sigThreadStarted = 1u32
    }
    if (!installSignalTrampoline(sig, slot + SLOT_OFF_ORIG_ACT)) { return false }
    rawWriteU32(slot + SLOT_OFF_MARKED, 1u32)
    return true
}

// Native thread, unattached while idle, so it never delays a safepoint or
// shutdown. Managed handlers attach through the N2C stub. It is not joined: a
// handler may itself exit the process.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedSignalThreadMain(_: UInt64): UInt64 {
    let semAddr = UInt64(unsafe { CPointer<UInt8>(inout g_sigSemWord).toUIntNative() })
    while (true) {
        let sig = takePendingSignal()
        if (sig < 0i32) {
            let p = u64ToU32Ptr(semAddr)
            if (!atomicTryDecrementU32(p, memLdU32(p, MEMORY_ORDER_ACQUIRE))) {
                let _ = sysFutexWaitRelNanos(semAddr, 0u32, SIGNAL_WAIT_NS)
            }
            continue
        }
        if (sig == SIG_NSIG) { continue }
        // Hold the runtime across the handler. After shutdown only the default is left.
        if (g_workerHook == 0u64) {
            dispatchOneSignal(sig)
        } else if (workerCall(MN_RETAIN, 0u64, 0u64) != 0u64) {
            dispatchOneSignal(sig)
            let _ = workerCall(MN_RELEASE, 0u64, 0u64)
        } else {
            defaultSignalAction(sig)
        }
    }
    return 0u64
}

// Take the default action from the dispatch thread. Signals whose default does
// not terminate the process must stay registered.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func defaultSignalAction(sig: Int32): Unit {
    let _ = sysUnblockSignal(sig)
    raiseDefaultAsSafe(sig)
    let _ = installSignalTrampoline(sig, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dispatchOneSignal(sig: Int32): Unit {
    let slots = g_sigSlotsPtr
    if (slots == 0u64 || sig <= 0i32 || sig >= SIG_NSIG) { return }
    let slot = sigSlotAddr(slots, sig)
    // Snapshot handler stack into the dedicated off-heap dispatcher buffer (no large stack frame).
    let snapAddr = slots + UInt64(SIG_NSIG) * SLOT_STRIDE
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    let cnt = rawReadU32(slot + SLOT_OFF_COUNT)
    if (cnt > 0u32) {
        rawMemCopy(snapAddr, slot + SLOT_OFF_HANDLERS, UInt64(cnt) * CJ_SIGACT_SIZE)
    }
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))

    var prevMask: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let prevAddr = UInt64(unsafe { CPointer<UInt8>(inout prevMask).toUIntNative() })
    var i: Int32 = Int32(cnt) - 1i32
    while (i >= 0i32) {
        let entry = snapAddr + UInt64(i) * CJ_SIGACT_SIZE
        let fnPtr = rawReadU64(entry + CJ_SIGACT_OFF_FN)
        if (fnPtr == 0u64) { break }
        sigOsSetMask(entry + CJ_SIGACT_OFF_MASK, prevAddr)
        let handled = (asmCallFn3(fnPtr, UInt64(sig), 0u64, 0u64) & 0xFFu64) != 0u64
        sigOsSetMask(prevAddr, 0u64)
        if (handled) { return }
        i = i - 1i32
    }
    defaultSignalAction(sig)
}

// =============================================================================
// 5. Public SignalStack & POSIX Interposition Entrypoints
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSignalMarkSig(sig: Int32): UInt64 {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return 0u64 }
    let slots = ensureSigSlots()
    if (slots == 0u64) { return 1u64 }
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    let ok = markSignalLocked(sig, sigSlotAddr(slots, sig))
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    return if (ok) { 0u64 } else { 1u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSignalAddHandler(sig: Int32, saPtr: UInt64): UInt64 {
    if (sig <= 0i32 || sig >= SIG_NSIG || saPtr == 0u64) { return 1u64 }
    let slots = ensureSigSlots()
    if (slots == 0u64) { return 1u64 }
    let slot = sigSlotAddr(slots, sig)
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    let cnt = rawReadU32(slot + SLOT_OFF_COUNT)
    // Publish the handler only once the OS action is in place.
    let ok = cnt < SIG_MAX_HANDLERS && markSignalLocked(sig, slot)
    if (ok) {
        rawMemCopy(slot + SLOT_OFF_HANDLERS + UInt64(cnt) * CJ_SIGACT_SIZE, saPtr, CJ_SIGACT_SIZE)
        rawWriteU32(slot + SLOT_OFF_COUNT, cnt + 1u32)
    }
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    return if (ok) { 0u64 } else { 1u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSignalRemoveHandler(sig: Int32, fnPtr: UInt64): UInt64 {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return 0u64 }
    let slots = g_sigSlotsPtr
    if (slots == 0u64) { return 0u64 }
    let slot = sigSlotAddr(slots, sig)
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    let cnt = rawReadU32(slot + SLOT_OFF_COUNT)
    var i: UInt32 = 0u32
    while (i < cnt) {
        let entry = slot + SLOT_OFF_HANDLERS + UInt64(i) * CJ_SIGACT_SIZE
        if (rawReadU64(entry + CJ_SIGACT_OFF_FN) == fnPtr) {
            var j = i
            while (j + 1u32 < cnt) {
                let dst = slot + SLOT_OFF_HANDLERS + UInt64(j) * CJ_SIGACT_SIZE
                let src = slot + SLOT_OFF_HANDLERS + UInt64(j + 1u32) * CJ_SIGACT_SIZE
                rawMemCopy(dst, src, CJ_SIGACT_SIZE)
                j = j + 1u32
            }
            rawWriteU32(slot + SLOT_OFF_COUNT, cnt - 1u32)
            break
        }
        i = i + 1u32
    }
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSigaction(sig: Int32, newAct: UInt64, oldAct: UInt64): Int32 {
    if (sig <= 0i32 || sig >= SIG_NSIG) {
        let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, 22u64, 0u64, 0u64, 0u64) // EINVAL
        return -1i32
    }
    let slots = g_sigSlotsPtr
    if (slots != 0u64) {
        let slot = sigSlotAddr(slots, sig)
        if (rawReadU32(slot + SLOT_OFF_MARKED) != 0u32) {
            var tmp: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64)
            let tmpAddr = UInt64(unsafe { CPointer<UInt8>(inout tmp).toUIntNative() })
            rawMemCopy(tmpAddr, slot + SLOT_OFF_ORIG_ACT, SIGACT_SIZE)
            if (newAct != 0u64) {
                rawMemCopy(slot + SLOT_OFF_ORIG_ACT, newAct, SIGACT_SIZE)
            }
            if (oldAct != 0u64) {
                rawMemCopy(oldAct, tmpAddr, SIGACT_SIZE)
            }
            return 0i32
        }
    }
    return Int32(rtHook(SCHED_HOOK_SIG_LIBC_ACTION, UInt64(sig), newAct, oldAct, 0u64))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSignal(sig: Int32, handler: UInt64): UInt64 {
    if (sig <= 0i32 || sig >= SIG_NSIG) {
        let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, 22u64, 0u64, 0u64, 0u64)
        return SIG_ERR_VAL
    }
    var sa: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64)
    let saAddr = UInt64(unsafe { CPointer<UInt8>(inout sa).toUIntNative() })
    rawWriteU64(saAddr + SIGACT_OFF_HANDLER, handler)
    rawWriteU32(saAddr + SIGACT_OFF_FLAGS, UInt32(SA_RESTART | SA_ONSTACK))
    let slots = g_sigSlotsPtr
    if (slots != 0u64) {
        let slot = sigSlotAddr(slots, sig)
        if (rawReadU32(slot + SLOT_OFF_MARKED) != 0u32) {
            let oldH = rawReadU64(slot + SLOT_OFF_ORIG_ACT + SIGACT_OFF_HANDLER)
            rawMemCopy(slot + SLOT_OFF_ORIG_ACT, saAddr, SIGACT_SIZE)
            return oldH
        }
    }
    let rc = Int32(rtHook(SCHED_HOOK_SIG_LIBC_ACTION, UInt64(sig), saAddr, saAddr, 0u64))
    if (rc == -1i32) { return SIG_ERR_VAL }
    return rawReadU64(saAddr + SIGACT_OFF_HANDLER)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSigprocmask(how: Int32, newSet: UInt64, oldSet: UInt64): Int32 {
    if (newSet == 0u64) {
        return Int32(rtHook(SCHED_HOOK_SIG_LIBC_PROCMASK, UInt64(how), 0u64, oldSet, 0u64))
    }
    var tmp: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let tmpAddr = UInt64(unsafe { CPointer<UInt8>(inout tmp).toUIntNative() })
    rawMemCopy(tmpAddr, newSet, SIGSET_BYTES)
    let slots = g_sigSlotsPtr
    if (slots != 0u64 && (how == SIG_BLOCK || how == SIG_SETMASK)) {
        var s: Int32 = 1i32
        while (s < SIG_NSIG) {
            if (rawReadU32(sigSlotAddr(slots, s) + SLOT_OFF_MARKED) != 0u32 && sigSetIsMember(tmpAddr, s)) {
                sigSetDelBit(tmpAddr, s)
            }
            s = s + 1i32
        }
    }
    return Int32(rtHook(SCHED_HOOK_SIG_LIBC_PROCMASK, UInt64(how), tmpAddr, oldSet, 0u64))
}

// Pure-Cangjie `CJ_MCC_AddSignalHandler` (`CompilerCalls.cpp:832-846`):
// Unblocks `SIGPIPE` before installing a user handler on `SIGPIPE`, then pushes
// `saPtr` onto the per-signal handler stack.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccAddSignalHandler(sig: Int32, saPtr: UInt64): UInt64 {
    if (sig == SIG_PIPE) {
        let _ = sysUnblockSignal(SIG_PIPE)
    }
    return schedLiveSignalAddHandler(sig, saPtr)
}

// Pure-Cangjie `CJ_MCC_RemoveSignalHandler` (`CompilerCalls.cpp:847-850`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccRemoveSignalHandler(sig: Int32, fnPtr: UInt64): UInt64 {
    return schedLiveSignalRemoveHandler(sig, fnPtr)
}

// Query helper for tests and diagnostics: returns current handler count on `sig`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSignalHandlerCount(sig: Int32): UInt32 {
    if (sig <= 0i32 || sig >= SIG_NSIG) { return 0u32 }
    let slots = g_sigSlotsPtr
    if (slots == 0u64) { return 0u32 }
    spinLockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    let cnt = rawReadU32(sigSlotAddr(slots, sig) + SLOT_OFF_COUNT)
    spinUnlockAddr(UInt64(unsafe { CPointer<UInt8>(inout g_sigHandlerLock).toUIntNative() }))
    return cnt
}
