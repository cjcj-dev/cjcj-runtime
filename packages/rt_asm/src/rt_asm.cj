// Layer 0a (`rt_asm`) — Pure-Cangjie Bare-Metal Assembly ABI Surface
//
// Invariants (DESIGN.md I1, I2, I3):
//   - Every function carries @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec.
//   - Leaf assembly primitives (syscall6, TLS/SP probes, cpu_pause, cpu_ticks, hardware
//     atomics) carry @FastNative ("gc-leaf-function" -> direct register call, zero C2NStub).
//   - Callback-invoking control-flow primitives (cj_ctx_swap, cj_stack_pivot_call,
//     cj_safepoint_poll_trampoline) preserve C2N/N2C saferegion balance under the
//     retained stack-switching stubs.

package rt_asm

// =============================================================================
// 1. ABI-Exact Context & Safepoint Frame Layouts
// =============================================================================

// Matches runtime/src/CJThread/src/runtime/schedule/include/inner/gas/x86/x86_64/context_offset.h:13-22
@When[os != "Windows"]
@C
public struct CjContextX64 {
    public var rsp: UInt64 = 0u64       // +0x00
    public var rbp: UInt64 = 0u64       // +0x08
    public var rbx: UInt64 = 0u64       // +0x10
    public var rip: UInt64 = 0u64       // +0x18
    public var r12: UInt64 = 0u64       // +0x20 (entryFn in cj_ctx_init)
    public var r13: UInt64 = 0u64       // +0x28 (arg in cj_ctx_init)
    public var r14: UInt64 = 0u64       // +0x30
    public var r15: UInt64 = 0u64       // +0x38 (ThreadLocalData*)
    public var mxcsr: UInt32 = 0u32     // +0x40
    public var fpucw: UInt16 = 0u16     // +0x44
    public var _pad: UInt16 = 0u16      // +0x46
    public var reserved: UInt64 = 0u64  // +0x48 (total = 80 bytes, 16B aligned)
}

// Win64 preserves RSI/RDI and XMM6-XMM15 in addition to the SysV callee-saved
// set.  Keep this layout target-selected so the same foreign surface can be
// used by the Windows context stubs without weakening the Linux ABI contract.
@When[os == "Windows"]
@C
public struct CjContextX64 {
    public var rsp: UInt64 = 0u64       // +0x00
    public var rbp: UInt64 = 0u64       // +0x08
    public var rbx: UInt64 = 0u64       // +0x10
    public var rsi: UInt64 = 0u64       // +0x18
    public var rdi: UInt64 = 0u64       // +0x20
    public var r12: UInt64 = 0u64       // +0x28
    public var r13: UInt64 = 0u64       // +0x30
    public var r14: UInt64 = 0u64       // +0x38
    public var r15: UInt64 = 0u64       // +0x40
    public var rip: UInt64 = 0u64       // +0x48
    public var mxcsr: UInt32 = 0u32     // +0x50
    public var fpucw: UInt16 = 0u16     // +0x54
    public var _pad: UInt16 = 0u16      // +0x56
    public var xmmWords: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64) // +0x58..+0xf7
    public var reserved: UInt64 = 0u64  // +0xf8 (total = 256 bytes, 16B aligned)
}

// Matches runtime/src/CJThread/src/runtime/schedule/include/inner/gas/arm/arm64/context_offset.h:13-39
@C
public struct CjContextA64 {
    public var x18: UInt64 = 0u64       // +0x00 (never clobbered on Apple ARM64)
    public var x19: UInt64 = 0u64       // +0x08 (entryFn in cj_ctx_init)
    public var x20: UInt64 = 0u64       // +0x10 (arg in cj_ctx_init)
    public var x21: UInt64 = 0u64       // +0x18
    public var x22: UInt64 = 0u64       // +0x20
    public var x23: UInt64 = 0u64       // +0x28
    public var x24: UInt64 = 0u64       // +0x30
    public var x25: UInt64 = 0u64       // +0x38
    public var x26: UInt64 = 0u64       // +0x40
    public var x27: UInt64 = 0u64       // +0x48
    public var x28: UInt64 = 0u64       // +0x50 (ThreadLocalData*)
    public var x29Fp: UInt64 = 0u64     // +0x58
    public var x30Lr: UInt64 = 0u64     // +0x60
    public var pc: UInt64 = 0u64        // +0x68
    public var sp: UInt64 = 0u64        // +0x70
    public var d8: UInt64 = 0u64        // +0x78
    public var d9: UInt64 = 0u64        // +0x80
    public var d10: UInt64 = 0u64       // +0x88
    public var d11: UInt64 = 0u64       // +0x90
    public var d12: UInt64 = 0u64       // +0x98
    public var d13: UInt64 = 0u64       // +0xa0
    public var d14: UInt64 = 0u64       // +0xa8
    public var d15: UInt64 = 0u64       // +0xb0
    public var fpcr: UInt64 = 0u64      // +0xb8 (total = 192 bytes, 16B aligned)
}

// Saved register frame created by cj_safepoint_poll_trampoline on x86_64 (384 bytes)
// Allows pure-Cangjie safepoint & ZGC barrier handlers to inspect/heal live GPR roots in place.
@C
public struct CjSafepointFrameX64 {
    public var rax: UInt64 = 0u64       // +0
    public var rbx: UInt64 = 0u64       // +8
    public var rcx: UInt64 = 0u64       // +16
    public var rdx: UInt64 = 0u64       // +24
    public var rdi: UInt64 = 0u64       // +32
    public var rsi: UInt64 = 0u64       // +40
    public var rbp: UInt64 = 0u64       // +48
    public var r8: UInt64 = 0u64        // +56
    public var r9: UInt64 = 0u64        // +64
    public var r10: UInt64 = 0u64       // +72
    public var r11: UInt64 = 0u64       // +80
    public var r12: UInt64 = 0u64       // +88
    public var r13: UInt64 = 0u64       // +96
    public var r14: UInt64 = 0u64       // +104
    public var r15: UInt64 = 0u64       // +112
    public var rflags: UInt64 = 0u64    // +120
    public var xmmWords: VArray<UInt64, $32> = VArray<UInt64, $32>(repeat: 0u64) // +128..+383
}

// =============================================================================
// 2. Stack/CFI Assembly Declarations
// =============================================================================

// These four entrypoints remain in the target .S files because they switch the
// active stack or must preserve hand-written CFI across a non-local transfer.
foreign func cj_ctx_init(
    ctx: CPointer<CjContextX64>,
    stackTop: UInt64,
    entryFn: CFunc<(UInt64) -> Unit>,
    arg: UInt64
): Unit

// Non-@FastNative in Stage A/B so C2N/N2C saferegion state balances across @C fiber entries.
foreign func cj_ctx_swap(
    fromCtx: CPointer<CjContextX64>,
    toCtx: CPointer<CjContextX64>
): Unit

foreign func cj_stack_pivot_call(
    newStackTop: UInt64,
    fnPtr: CFunc<(UInt64, UInt64) -> UInt64>,
    arg0: UInt64,
    arg1: UInt64
): UInt64

foreign func cj_safepoint_poll_trampoline(): Unit

// =============================================================================
// 3. Exported Zero-Allocation Pure-Cangjie L0a Wrappers
// =============================================================================

@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmSyscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): Int64 {
    var result = nr
    unsafe {
        asm!("syscall",
            result = inout("rax") result,
            a0 = in("rdi") a0,
            a1 = in("rsi") a1,
            a2 = in("rdx") a2,
            a3 = in("r10") a3,
            a4 = in("r8") a4,
            a5 = in("r9") a5,
            options(nostack), clobber_abi("C"))
    }
    return result
}

@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmSyscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): Int64 {
    var result = a0
    unsafe {
        asm!("svc #0",
            result = inout("x0") result,
            a1 = in("x1") a1,
            a2 = in("x2") a2,
            a3 = in("x3") a3,
            a4 = in("x4") a4,
            a5 = in("x5") a5,
            nr = in("x8") nr,
            options(nostack), clobber_abi("C"))
    }
    return result
}

@When[(arch == "x86_64" || arch == "aarch64") && (os == "macOS" || os == "Windows")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmSyscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): Int64 {
    return -38
}

// The live sync layer calls a callback selected from the runtime hook table.
// This is intentionally not a leaf: the selected callback may park the current
// cjthread, so the inline body keeps the normal C ABI clobber set and stack.
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSyncHookCall(op: UInt64, arg0: UInt64, arg1: UInt64, arg2: UInt64): UInt64 {
    var fnPtr = 0u64
    var result = 0u64
    unsafe {
        asm!("mov rax, qword ptr [rip + g_cj_sync_hooks]\ntest rax, rax\nje .Lsync_hook_none\nmov rax, qword ptr [rax + {op} * 8]\ntest rax, rax\nje .Lsync_hook_none\ncall rax\njmp .Lsync_hook_done\n.Lsync_hook_none:\nxor rax, rax\n.Lsync_hook_done:",
            fnPtr = inout("rax") fnPtr => result,
            op = inout("rcx") op => _,
            arg0 = inout("rdi") arg0 => _,
            arg1 = inout("rsi") arg1 => _,
            arg2 = inout("rdx") arg2 => _,
            clobber_abi("C"))
    }
    return result
}

@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSyncHookCall(op: UInt64, arg0: UInt64, arg1: UInt64, arg2: UInt64): UInt64 {
    var fnPtr = 0u64
    var result = 0u64
    unsafe {
        asm!("adrp x9, g_cj_sync_hooks\nldr x9, [x9, :lo12:g_cj_sync_hooks]\ncbz x9, 1f\nldr x9, [x9, x3, lsl #3]\ncbz x9, 1f\nblr x9\nb 2f\n1: mov x0, #0\n2:",
            arg0 = inout("x0") arg0 => result,
            arg1 = inout("x1") arg1 => _,
            arg2 = inout("x2") arg2 => _,
            op = inout("x3") op => _,
            fnPtr = inout("x9") fnPtr => _,
            clobber_abi("C"))
    }
    return result
}

// Install the off-heap callback table used by the live sync layer.  Keeping
// this as inline assembly avoids reintroducing a C wrapper or an exported leaf
// symbol solely for one global pointer store.
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSyncHookTable(table: UInt64): Unit {
    unsafe {
        asm!("mov qword ptr [rip + g_cj_sync_hooks], {table}",
            table = in("rdi") table,
            options(nostack))
    }
}

@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSyncHookTable(table: UInt64): Unit {
    unsafe {
        asm!("adrp x9, g_cj_sync_hooks\nadd x9, x9, :lo12:g_cj_sync_hooks\nstr {table}, [x9]",
            table = in("x0") table,
            out("x9") _,
            options(nostack))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmCtxInit(
    ctx: CPointer<CjContextX64>,
    stackTop: UInt64,
    entryFn: CFunc<(UInt64) -> Unit>,
    arg: UInt64
): Unit {
    unsafe { cj_ctx_init(ctx, stackTop, entryFn, arg) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmCtxSwap(
    fromCtx: CPointer<CjContextX64>,
    toCtx: CPointer<CjContextX64>
): Unit {
    unsafe { cj_ctx_swap(fromCtx, toCtx) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmStackPivotCall(
    newStackTop: UInt64,
    fnPtr: CFunc<(UInt64, UInt64) -> UInt64>,
    arg0: UInt64,
    arg1: UInt64
): UInt64 {
    return unsafe { cj_stack_pivot_call(newStackTop, fnPtr, arg0, arg1) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSafepointHandler(
    handler: CFunc<(CPointer<CjSafepointFrameX64>, UInt64) -> Unit>
): Unit {
    unsafe {
        asm!("mov qword ptr [rip + g_cj_safepoint_handler], {handler}",
            handler = in("rdi") handler,
            options(nostack))
    }
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSafepointHandler(
    handler: CFunc<(CPointer<CjSafepointFrameX64>, UInt64) -> Unit>
): Unit {
    unsafe {
        asm!("adrp x9, g_cj_safepoint_handler\nadd x9, x9, :lo12:g_cj_safepoint_handler\nstr {handler}, [x9]",
            handler = in("x0") handler,
            out("x9") _,
            options(nostack))
    }
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSafepointHandler(
    handler: CFunc<(CPointer<CjSafepointFrameX64>, UInt64) -> Unit>
): Unit {
    unsafe {
        asm!("adrp x9, _g_cj_safepoint_handler@PAGE\nadd x9, x9, _g_cj_safepoint_handler@PAGEOFF\nstr {handler}, [x9]",
            handler = in("x0") handler,
            out("x9") _,
            options(nostack))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmTriggerSafepointPoll(): Unit {
    unsafe { cj_safepoint_poll_trampoline() }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadSp(): UInt64 {
    var out = 0u64
    unsafe { asm!("lea {out}, [rsp + 8]", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadSp(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, sp", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

// Frame pointer of the calling Cangjie frame; entry point for frame-chain stack walks
// (C++ counterpart: `UnwindStack/` `GetCallerFrameAddress` / `__builtin_frame_address(0)`).
@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadFp(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, rbp", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadFp(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, x29", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, qword ptr fs:[0]", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "x86_64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, qword ptr gs:[0]", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "x86_64" && os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, qword ptr gs:[0x30]", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    var out = 0u64
    unsafe { asm!("mrs {out}, tpidr_el0", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    var out = 0u64
    unsafe { asm!("mrs {out}, TPIDRRO_EL0", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmManagedTls(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, r15", out = out("rax") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmManagedTls(): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, x28", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuPause(): Unit {
    unsafe { asm!("pause", options(nomem, nostack, preserves_flags)) }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuPause(): Unit {
    unsafe { asm!("yield", options(nomem, nostack, preserves_flags)) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuTicks(): UInt64 {
    var lo = 0u32
    var hi = 0u32
    unsafe { asm!("rdtsc", lo = out("eax") lo, hi = out("edx") hi, options(nomem, nostack, preserves_flags)) }
    return (UInt64(hi) << 32) | UInt64(lo)
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuTicks(): UInt64 {
    var out = 0u64
    unsafe { asm!("mrs {out}, cntvct_el0", out = out("x0") out, options(nomem, nostack, preserves_flags)) }
    return out
}

// Address of one of 8 zero-initialized `.bss` root-pointer slots for CAS-based
// singleton initialization across L1-L4 packages (zero heap, race-free on x86_64/AArch64).
public const RT_ROOT_SLOT_LOADER: UInt64 = 0u64
public const RT_ROOT_SLOT_SYNC_POOL: UInt64 = 1u64
public const RT_ROOT_SLOT_EH_TABLE: UInt64 = 2u64
public const RT_ROOT_SLOT_CORE_API: UInt64 = 5u64

@When[arch == "x86_64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmRtRootSlot(idx: UInt64): CPointer<UInt64> {
    var slot = idx
    var out = 0u64
    unsafe {
        asm!("and {slot}, 7\nlea {out}, [rip + cj_rt_root_slots_bss]\nlea {out}, [{out} + {slot} * 8]",
            slot = inout("rcx") slot,
            out = out("rax") out,
            options(nomem, nostack))
    }
    return CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(out) })
}

@When[arch == "x86_64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmRtRootSlot(idx: UInt64): CPointer<UInt64> {
    var slot = idx
    var out = 0u64
    unsafe {
        asm!("and {slot}, 7\nlea {out}, [rip + _cj_rt_root_slots_bss]\nlea {out}, [{out} + {slot} * 8]",
            slot = inout("rcx") slot,
            out = out("rax") out,
            options(nomem, nostack))
    }
    return CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(out) })
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmRtRootSlot(idx: UInt64): CPointer<UInt64> {
    var slot = idx
    unsafe {
        asm!("and {slot}, {slot}, #7\nadrp x1, cj_rt_root_slots_bss\nadd x1, x1, :lo12:cj_rt_root_slots_bss\nadd {slot}, x1, {slot}, lsl #3",
            slot = inout("x0") slot,
            out("x1") _,
            options(nomem, nostack, preserves_flags))
    }
    return CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(slot) })
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmRtRootSlot(idx: UInt64): CPointer<UInt64> {
    var slot = idx
    unsafe {
        asm!("and {slot}, {slot}, #7\nadrp x1, _cj_rt_root_slots_bss@PAGE\nadd x1, x1, _cj_rt_root_slots_bss@PAGEOFF\nadd {slot}, x1, {slot}, lsl #3",
            slot = inout("x0") slot,
            out("x1") _,
            options(nomem, nostack, preserves_flags))
    }
    return CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(slot) })
}

// Low-level hardware atomic entrypoints exposed to Layer 1 (`rt_mem`)
@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU32(ptr: CPointer<UInt32>, order: Int32): UInt32 {
    var out = 0u32
    unsafe { asm!("mov {out}, [{ptr}]", out = out("eax") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    if (order == 5i32) {
        var tmp = val
        unsafe { asm!("xchg [{ptr}], {tmp}", ptr = in("reg") ptr, tmp = inout("eax") tmp, options(nostack)) }
    } else {
        unsafe { asm!("mov [{ptr}], {val}", ptr = in("reg") ptr, val = in("reg") val, options(nostack)) }
    }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32 {
    var old = expected
    unsafe { asm!("lock cmpxchg [{ptr}], {desired}", old = inout("eax") old, desired = in("reg") desired, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = val
    unsafe { asm!("xchg [{ptr}], {old}", old = inout("eax") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = val
    unsafe { asm!("lock xadd [{ptr}], {old}", old = inout("eax") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    unsafe {
        asm!("mov {old}, [{ptr}]\n.Lretry_or32: mov {next}, {old}\n or {next}, {val}\n lock cmpxchg [{ptr}], {next}\n jne .Lretry_or32",
            old = out("eax") old, next = out("ecx") next,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    unsafe {
        asm!("mov {old}, [{ptr}]\n.Lretry_and32: mov {next}, {old}\n and {next}, {val}\n lock cmpxchg [{ptr}], {next}\n jne .Lretry_and32",
            old = out("eax") old, next = out("ecx") next,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU64(ptr: CPointer<UInt64>, order: Int32): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, [{ptr}]", out = out("rax") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    if (order == 5i32) {
        var tmp = val
        unsafe { asm!("xchg [{ptr}], {tmp}", ptr = in("reg") ptr, tmp = inout("rax") tmp, options(nostack)) }
    } else {
        unsafe { asm!("mov [{ptr}], {val}", ptr = in("reg") ptr, val = in("reg") val, options(nostack)) }
    }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = expected
    unsafe { asm!("lock cmpxchg [{ptr}], {desired}", old = inout("rax") old, desired = in("reg") desired, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = val
    unsafe { asm!("xchg [{ptr}], {old}", old = inout("rax") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = val
    unsafe { asm!("lock xadd [{ptr}], {old}", old = inout("rax") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    unsafe {
        asm!("mov {old}, [{ptr}]\n.Lretry_or64: mov {next}, {old}\n or {next}, {val}\n lock cmpxchg [{ptr}], {next}\n jne .Lretry_or64",
            old = out("rax") old, next = out("rcx") next,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    unsafe {
        asm!("mov {old}, [{ptr}]\n.Lretry_and64: mov {next}, {old}\n and {next}, {val}\n lock cmpxchg [{ptr}], {next}\n jne .Lretry_and64",
            old = out("rax") old, next = out("rcx") next,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU32(ptr: CPointer<UInt32>, order: Int32): UInt32 {
    var out = 0u32
    unsafe { asm!("ldar {out:w}, [{ptr}]", out = out("w0") out, ptr = in("x1") ptr, options(nostack)) }
    return out
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU32(ptr: CPointer<UInt32>, order: Int32): UInt32 {
    var out = 0u32
    unsafe { asm!("ldr {out:w}, [{ptr}]", out = out("w0") out, ptr = in("x1") ptr, options(nostack)) }
    return out
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    unsafe { asm!("stlr {val:w}, [{ptr}]", val = in("w1") val, ptr = in("x0") ptr, options(nostack)) }
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    if (order == 5i32) {
        var tmp = val
        var old = 0u32
        var status = 0u32
        unsafe { asm!(".Lstore32: ldaxr {old:w}, [{ptr}]\nstlxr {status:w}, {tmp:w}, [{ptr}]\ncbnz {status:w}, .Lstore32", tmp = inout("w1") tmp, old = out("w2") old, status = out("w3") status, ptr = in("x0") ptr, options(nostack)) }
    } else {
        unsafe { asm!("str {val:w}, [{ptr}]", val = in("w1") val, ptr = in("x0") ptr, options(nostack)) }
    }
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32 {
    var old = 0u32
    var status = 0u32
    unsafe { asm!(".Lcas32: ldaxr {old:w}, [{ptr}]\ncmp {old:w}, {expected:w}\nb.ne .Lcas32_done\nstlxr {status:w}, {desired:w}, [{ptr}]\ncbnz {status:w}, .Lcas32\n.Lcas32_done:", old = out("w3") old, status = out("w4") status, ptr = in("x0") ptr, expected = in("w1") expected, desired = in("w2") desired, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32 {
    var old = 0u32
    var status = 0u32
    unsafe { asm!("1: ldaxr {old:w}, [{ptr}]\ncmp {old:w}, {expected:w}\nb.ne 2f\nstlxr {status:w}, {desired:w}, [{ptr}]\ncbnz {status:w}, 1b\n2:", old = out("w3") old, status = out("w4") status, ptr = in("x0") ptr, expected = in("w1") expected, desired = in("w2") desired, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var status = 0u32
    unsafe { asm!(".Lxchg32: ldaxr {old:w}, [{ptr}]\nstlxr {status:w}, {val:w}, [{ptr}]\ncbnz {status:w}, .Lxchg32", old = out("w3") old, status = out("w4") status, ptr = in("x0") ptr, val = in("w1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var tmp = val
    var old = 0u32
    var status = 0u32
    unsafe { asm!(".Lxchg32darwin: ldaxr {old:w}, [{ptr}]\nstlxr {status:w}, {tmp:w}, [{ptr}]\ncbnz {status:w}, .Lxchg32darwin", tmp = inout("w1") tmp, old = out("w2") old, status = out("w3") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Ladd32: ldaxr {old:w}, [{ptr}]\nadd {next:w}, {old:w}, {val:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Ladd32", old = out("w3") old, next = out("w5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("w1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var tmp = val
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Ladd32darwin: ldaxr {old:w}, [{ptr}]\nadd {next:w}, {old:w}, {tmp:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Ladd32darwin", tmp = inout("w1") tmp, old = out("w2") old, next = out("w3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Lor32: ldaxr {old:w}, [{ptr}]\norr {next:w}, {old:w}, {val:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Lor32", old = out("w3") old, next = out("w5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("w1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var tmp = val
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Lor32darwin: ldaxr {old:w}, [{ptr}]\norr {next:w}, {old:w}, {tmp:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Lor32darwin", tmp = inout("w1") tmp, old = out("w2") old, next = out("w3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Land32: ldaxr {old:w}, [{ptr}]\nand {next:w}, {old:w}, {val:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Land32", old = out("w3") old, next = out("w5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("w1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var tmp = val
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe { asm!(".Land32darwin: ldaxr {old:w}, [{ptr}]\nand {next:w}, {old:w}, {tmp:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, .Land32darwin", tmp = inout("w1") tmp, old = out("w2") old, next = out("w3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU64(ptr: CPointer<UInt64>, order: Int32): UInt64 {
    var out = 0u64
    unsafe { asm!("ldar {out}, [{ptr}]", out = out("x0") out, ptr = in("x1") ptr, options(nostack)) }
    return out
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU64(ptr: CPointer<UInt64>, order: Int32): UInt64 {
    var out = 0u64
    unsafe { asm!("ldr {out}, [{ptr}]", out = out("x0") out, ptr = in("x1") ptr, options(nostack)) }
    return out
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    unsafe { asm!("stlr {val}, [{ptr}]", val = in("x1") val, ptr = in("x0") ptr, options(nostack)) }
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    if (order == 5i32) {
        var tmp = val
        var old = 0u64
        var status = 0u32
        unsafe { asm!(".Lstore64: ldaxr {old}, [{ptr}]\nstlxr {status:w}, {tmp}, [{ptr}]\ncbnz {status:w}, .Lstore64", tmp = inout("x1") tmp, old = out("x2") old, status = out("w3") status, ptr = in("x0") ptr, options(nostack)) }
    } else {
        unsafe { asm!("str {val}, [{ptr}]", val = in("x1") val, ptr = in("x0") ptr, options(nostack)) }
    }
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = 0u64
    var status = 0u32
    unsafe { asm!(".Lcas64: ldaxr {old}, [{ptr}]\ncmp {old}, {expected}\nb.ne .Lcas64_done\nstlxr {status:w}, {desired}, [{ptr}]\ncbnz {status:w}, .Lcas64\n.Lcas64_done:", old = out("x3") old, status = out("w4") status, ptr = in("x0") ptr, expected = in("x1") expected, desired = in("x2") desired, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = 0u64
    var status = 0u32
    unsafe { asm!("1: ldaxr {old}, [{ptr}]\ncmp {old}, {expected}\nb.ne 2f\nstlxr {status:w}, {desired}, [{ptr}]\ncbnz {status:w}, 1b\n2:", old = out("x3") old, status = out("w4") status, ptr = in("x0") ptr, expected = in("x1") expected, desired = in("x2") desired, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var status = 0u32
    unsafe { asm!(".Lxchg64: ldaxr {old}, [{ptr}]\nstlxr {status:w}, {val}, [{ptr}]\ncbnz {status:w}, .Lxchg64", old = out("x3") old, status = out("w4") status, ptr = in("x0") ptr, val = in("x1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var tmp = val
    var old = 0u64
    var status = 0u32
    unsafe { asm!(".Lxchg64darwin: ldaxr {old}, [{ptr}]\nstlxr {status:w}, {tmp}, [{ptr}]\ncbnz {status:w}, .Lxchg64darwin", tmp = inout("x1") tmp, old = out("x2") old, status = out("w3") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Ladd64: ldaxr {old}, [{ptr}]\nadd {next}, {old}, {val}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Ladd64", old = out("x3") old, next = out("x5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("x1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var tmp = val
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Ladd64darwin: ldaxr {old}, [{ptr}]\nadd {next}, {old}, {tmp}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Ladd64darwin", tmp = inout("x1") tmp, old = out("x2") old, next = out("x3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Lor64: ldaxr {old}, [{ptr}]\norr {next}, {old}, {val}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Lor64", old = out("x3") old, next = out("x5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("x1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var tmp = val
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Lor64darwin: ldaxr {old}, [{ptr}]\norr {next}, {old}, {tmp}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Lor64darwin", tmp = inout("x1") tmp, old = out("x2") old, next = out("x3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os != "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Land64: ldaxr {old}, [{ptr}]\nand {next}, {old}, {val}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Land64", old = out("x3") old, next = out("x5") next, status = out("w4") status, ptr = in("x0") ptr, val = in("x1") val, options(nostack)) }
    return old
}

@When[arch == "aarch64" && os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var tmp = val
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe { asm!(".Land64darwin: ldaxr {old}, [{ptr}]\nand {next}, {old}, {tmp}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, .Land64darwin", tmp = inout("x1") tmp, old = out("x2") old, next = out("x3") next, status = out("w4") status, ptr = in("x0") ptr, options(nostack)) }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceAcquire(): Unit {
    unsafe { asm!("", options(nostack)) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceRelease(): Unit {
    unsafe { asm!("", options(nostack)) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceSeqCst(): Unit {
    unsafe { asm!("mfence", options(nostack)) }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceAcquire(): Unit {
    unsafe { asm!("dmb ishld", options(nostack)) }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceRelease(): Unit {
    unsafe { asm!("dmb ish", options(nostack)) }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceSeqCst(): Unit {
    unsafe { asm!("dmb ish", options(nostack)) }
}
