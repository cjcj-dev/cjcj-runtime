// Layer 3c (`rt_eh`) — Safepoint Polling Page & Zero-Libc Signal Fault Classifier.
//
// C++ anchors:
//   - `SignalManager.cpp` / `Signal/SignalStack.cpp`
//   - `Mutator/MutatorManager.cpp` (safepoint polling page arm via `mprotect(PROT_NONE)` and
//      disarm via `mprotect(PROT_READ)`)
//   - Linux `siginfo_t` `si_code` disambiguation: `SEGV_MAPERR (1)`, `SEGV_ACCERR (2)`,
//      `SI_KERNEL (128)` (critical when `si_addr == 0`, e.g., non-canonical address vs null deref!).
//
// Zero managed heap allocation, zero libc, 100% `@NoHeapAlloc` & `--freestanding`-clean.

package rt_eh

import rt_sys.{
    sysMmap,
    sysMprotect,
    sysMunmap,
    VMEM_PROT_NONE,
    VMEM_PROT_READ,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    SYS_DEFAULT_PAGE_SIZE
}
@When[os == "macOS" || os == "iOS"]
import rt_sys.sysDarwinPageSize
@When[os == "Windows"]
import rt_sys.sysWinPageSize

// Linux `<asm-generic/siginfo.h>` `si_code` values for `SIGSEGV`.
public const SIG_SEGV_MAPERR: Int32 = 1i32
public const SIG_SEGV_ACCERR: Int32 = 2i32
public const SIG_SI_KERNEL: Int32 = 128i32

// Fault classification outcomes.
public const FAULT_UNKNOWN: Int32 = 0i32
public const FAULT_SAFEPOINT_POLL: Int32 = 1i32
public const FAULT_STACK_OVERFLOW: Int32 = 2i32
public const FAULT_NULL_DEREF: Int32 = 3i32
public const FAULT_NON_CANONICAL: Int32 = 4i32

// Null-deref guard window (first 64 KiB on Linux, `mmap_min_addr`).
public const NULL_DEREF_GUARD_BYTES: UInt64 = 65536u64

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
const SAFEPOINT_PAGE_FALLBACK: UInt64 = 16384u64
@When[(os != "macOS" && os != "iOS") || arch != "aarch64"]
const SAFEPOINT_PAGE_FALLBACK: UInt64 = SYS_DEFAULT_PAGE_SIZE

var g_safepointPage: UInt64 = 0u64
var g_safepointPageSize: UInt64 = 0u64
var g_safepointArmed: UInt32 = 0u32

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func safepointQueryPageSize(): UInt64 {
    let sz = sysDarwinPageSize()
    return if (sz >= 4096u64 && (sz & (sz - 1u64)) == 0u64) { sz } else { SAFEPOINT_PAGE_FALLBACK }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func safepointQueryPageSize(): UInt64 {
    let sz = UInt64(sysWinPageSize())
    return if (sz >= 4096u64 && (sz & (sz - 1u64)) == 0u64) { sz } else { SAFEPOINT_PAGE_FALLBACK }
}

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func safepointQueryPageSize(): UInt64 {
    return SAFEPOINT_PAGE_FALLBACK
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func safepointPageBytes(): UInt64 {
    let sz = g_safepointPageSize
    return if (sz != 0u64) { sz } else { SAFEPOINT_PAGE_FALLBACK }
}

// Allocates the global OS-page-sized safepoint polling page (initially `PROT_READ` = disarmed).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func safepointPageInit(): UInt64 {
    if (g_safepointPage != 0u64) {
        return g_safepointPage
    }
    let pageSize = safepointQueryPageSize()
    let r = sysMmap(
        0u64,
        pageSize,
        VMEM_PROT_READ,
        VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS,
        -1i32,
        0u64
    )
    if (r.isErr()) {
        return 0u64
    }
    g_safepointPageSize = pageSize
    g_safepointPage = r.valU64()
    g_safepointArmed = 0u32
    return g_safepointPage
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func safepointPageAddr(): UInt64 {
    return g_safepointPage
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func safepointPageIsArmed(): Bool {
    return g_safepointArmed != 0u32
}

// Arms the safepoint polling page (`mprotect(PROT_NONE)`) so polling loads trap into SIGSEGV.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func safepointPageArm(): Bool {
    let page = g_safepointPage
    if (page == 0u64) {
        return false
    }
    let r = sysMprotect(page, safepointPageBytes(), VMEM_PROT_NONE)
    if (r.isErr()) {
        return false
    }
    g_safepointArmed = 1u32
    return true
}

// Disarms the safepoint polling page (`mprotect(PROT_READ)`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func safepointPageDisarm(): Bool {
    let page = g_safepointPage
    if (page == 0u64) {
        return false
    }
    let r = sysMprotect(page, safepointPageBytes(), VMEM_PROT_READ)
    if (r.isErr()) {
        return false
    }
    g_safepointArmed = 0u32
    return true
}

// Releases the safepoint polling page (for clean shutdown / tests).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func safepointPageDestroy(): Unit {
    let page = g_safepointPage
    if (page != 0u64) {
        let pageSize = safepointPageBytes()
        g_safepointPage = 0u64
        g_safepointPageSize = 0u64
        g_safepointArmed = 0u32
        let _ = sysMunmap(page, pageSize)
    }
}

// Classifies a `SIGSEGV` fault using `(siAddr, siCode, stackGuardBase, stackGuardSize)`.
// Respects the `si_addr == 0` ambiguity: `si_code == SI_KERNEL (128)` indicates a non-canonical
// pointer dereference (e.g. poisoned/colored pointer), NOT a null-pointer dereference!
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func classifySegvFault(
    siAddr: UInt64,
    siCode: Int32,
    stackGuardBase: UInt64,
    stackGuardSize: UInt64
): Int32 {
    if (siAddr == 0u64 && siCode == SIG_SI_KERNEL) {
        return FAULT_NON_CANONICAL
    }
    let spPage = g_safepointPage
    if (spPage != 0u64 && siAddr >= spPage && siAddr < spPage + safepointPageBytes() && siCode == SIG_SEGV_ACCERR) {
        return FAULT_SAFEPOINT_POLL
    }
    if (stackGuardBase != 0u64 && stackGuardSize != 0u64 &&
        siAddr >= stackGuardBase && siAddr < stackGuardBase + stackGuardSize) {
        return FAULT_STACK_OVERFLOW
    }
    if (siAddr < NULL_DEREF_GUARD_BYTES && siCode == SIG_SEGV_MAPERR) {
        return FAULT_NULL_DEREF
    }
    return FAULT_UNKNOWN
}
