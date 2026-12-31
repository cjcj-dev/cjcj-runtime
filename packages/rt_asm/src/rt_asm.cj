// Layer 0a (`rt_asm`) — Pure-Cangjie Bare-Metal Assembly ABI Surface
//
// Invariants (DESIGN.md I1, I2, I3):
//   - Every function carries @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec.
//   - Leaf assembly primitives (syscall6, TLS/SP probes, cpu_pause, cpu_ticks, hardware
//     atomics) carry @FastNative ("gc-leaf-function" -> direct register call, zero C2NStub).
//   - Callback-invoking control-flow primitives (cj_ctx_swap, cj_stack_pivot_call,
//     cj_safepoint_poll_trampoline) preserve C2N/N2C saferegion balance under Stage-A/B
//     cjc 0.0.6 and become direct @RuntimeFn calls in Stage C.

package rt_asm

// =============================================================================
// 1. ABI-Exact Context & Safepoint Frame Layouts
// =============================================================================

// Matches runtime/src/CJThread/src/runtime/schedule/include/inner/gas/x86/x86_64/context_offset.h:13-22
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

// Cooperative context layout for Win64 x86_64 (`asm/x86_64_win.cj:104-160`, 256 bytes, 16B aligned).
@C
public struct CjContextWin64 {
    public var rsp: UInt64 = 0u64       // +0x00
    public var rbp: UInt64 = 0u64       // +0x08
    public var rbx: UInt64 = 0u64       // +0x10
    public var rsi: UInt64 = 0u64       // +0x18
    public var rdi: UInt64 = 0u64       // +0x20
    public var r12: UInt64 = 0u64       // +0x28 (entryFn in cj_ctx_init)
    public var r13: UInt64 = 0u64       // +0x30 (arg in cj_ctx_init)
    public var r14: UInt64 = 0u64       // +0x38
    public var r15: UInt64 = 0u64       // +0x40 (ThreadLocalData*)
    public var rip: UInt64 = 0u64       // +0x48
    public var mxcsr: UInt32 = 0u32     // +0x50
    public var fpucw: UInt16 = 0u16     // +0x54
    public var _pad: UInt16 = 0u16      // +0x56
    public var xmmWords: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64) // +0x58..+0xf7 (xmm6..xmm15)
    public var reserved: UInt64 = 0u64  // +0xf8 (total = 256 bytes, 16B aligned)
}

// Saved register frame created by cj_safepoint_poll_trampoline on AArch64 (784 bytes).
@C
public struct CjSafepointFrameA64 {
    public var x29Fp: UInt64 = 0u64     // +0x00
    public var x30Lr: UInt64 = 0u64     // +0x08
    public var xRegs: VArray<UInt64, $30> = VArray<UInt64, $30>(repeat: 0u64) // +0x10..+0xff (x0..x29)
    public var nzcv: UInt64 = 0u64      // +0x100
    public var _pad: UInt64 = 0u64      // +0x108
    public var qWords: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64) // +0x110..+0x30f (q0..q31)
}

@When[arch == "x86_64" && os != "Windows"]
public type CjContext = CjContextX64
@When[arch == "x86_64" && os == "Windows"]
public type CjContext = CjContextWin64
@When[arch == "aarch64"]
public type CjContext = CjContextA64

@When[arch == "x86_64"]
public type CjSafepointFrame = CjSafepointFrameX64
@When[arch == "aarch64"]
public type CjSafepointFrame = CjSafepointFrameA64

// =============================================================================
// 2. Foreign Assembly Declarations (globalAsm entry points)
// =============================================================================

@FastNative
foreign func cj_sys_syscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): Int64

@FastNative
foreign func cj_ctx_init(
    ctx: CPointer<CjContext>,
    stackTop: UInt64,
    entryFn: CFunc<(UInt64) -> Unit>,
    arg: UInt64
): Unit

// Non-@FastNative in Stage A/B so C2N/N2C saferegion state balances across @C fiber entries.
foreign func cj_ctx_swap(
    fromCtx: CPointer<CjContext>,
    toCtx: CPointer<CjContext>
): Unit

foreign func cj_stack_pivot_call(
    newStackTop: UInt64,
    fnPtr: CFunc<(UInt64, UInt64) -> UInt64>,
    arg0: UInt64,
    arg1: UInt64
): UInt64

@FastNative
foreign func cj_sync_set_hooks(table: UInt64): Unit

@FastNative
foreign func cj_sync_hook_call(
    index: UInt64,
    arg0: UInt64,
    arg1: UInt64,
    arg2: UInt64
): UInt64

@FastNative
foreign func cj_set_safepoint_handler(
    handler: CFunc<(CPointer<CjSafepointFrame>, UInt64) -> Unit>
): Unit

foreign func cj_safepoint_poll_trampoline(): Unit

@FastNative
foreign func cj_read_sp(): UInt64

// Caller's frame pointer (x86_64 %rbp / AArch64 x29): leaf routine, no frame of its own.
@FastNative
foreign func cj_read_fp(): UInt64

@FastNative
foreign func cj_tls_base(): UInt64

@FastNative
foreign func cj_get_managed_tls(): UInt64

@FastNative
foreign func cj_cpu_pause(): Unit

@FastNative
foreign func cj_cpu_ticks(): UInt64

@FastNative
foreign func cj_rt_root_slot(idx: UInt64): CPointer<UInt64>

// Stage-A/B Hardware Lock-Free Atomics (asm/x86_64.cj and asm/aarch64.cj)
@FastNative
foreign func cj_atomic_load_u32(ptr: CPointer<UInt32>, order: Int32): UInt32
@FastNative
foreign func cj_atomic_store_u32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit
@FastNative
foreign func cj_atomic_cas_u32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32
@FastNative
foreign func cj_atomic_xchg_u32(ptr: CPointer<UInt32>, val: UInt32): UInt32
@FastNative
foreign func cj_atomic_fetch_add_u32(ptr: CPointer<UInt32>, val: UInt32): UInt32
@FastNative
foreign func cj_atomic_fetch_or_u32(ptr: CPointer<UInt32>, val: UInt32): UInt32
@FastNative
foreign func cj_atomic_fetch_and_u32(ptr: CPointer<UInt32>, val: UInt32): UInt32

@FastNative
foreign func cj_atomic_load_u64(ptr: CPointer<UInt64>, order: Int32): UInt64
@FastNative
foreign func cj_atomic_store_u64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit
@FastNative
foreign func cj_atomic_cas_u64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64
@FastNative
foreign func cj_atomic_xchg_u64(ptr: CPointer<UInt64>, val: UInt64): UInt64
@FastNative
foreign func cj_atomic_fetch_add_u64(ptr: CPointer<UInt64>, val: UInt64): UInt64
@FastNative
foreign func cj_atomic_fetch_or_u64(ptr: CPointer<UInt64>, val: UInt64): UInt64
@FastNative
foreign func cj_atomic_fetch_and_u64(ptr: CPointer<UInt64>, val: UInt64): UInt64

@FastNative
foreign func cj_atomic_fence_acq(): Unit
@FastNative
foreign func cj_atomic_fence_rel(): Unit
@FastNative
foreign func cj_atomic_fence_seqcst(): Unit

@FastNative
foreign func cj_sched_hook_call(op: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, a3: UInt64): UInt64

@FastNative
foreign func cj_call_fn3(fnAddr: UInt64, a0: UInt64, a1: UInt64, a2: UInt64): UInt64

@FastNative
foreign func cj_call_fn3_with_tls(fnAddr: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, tls: UInt64): UInt64

// =============================================================================
// 3. Exported Zero-Allocation Pure-Cangjie L0a Wrappers
// =============================================================================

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
    return unsafe { cj_sys_syscall6(nr, a0, a1, a2, a3, a4, a5) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmCtxInit(
    ctx: CPointer<CjContext>,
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
    fromCtx: CPointer<CjContext>,
    toCtx: CPointer<CjContext>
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

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSafepointHandler(
    handler: CFunc<(CPointer<CjSafepointFrame>, UInt64) -> Unit>
): Unit {
    unsafe { cj_set_safepoint_handler(handler) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmTriggerSafepointPoll(): Unit {
    unsafe { cj_safepoint_poll_trampoline() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadSp(): UInt64 {
    return unsafe { cj_read_sp() }
}

// Frame pointer of the calling Cangjie frame; entry point for frame-chain stack walks
// (C++ counterpart: `UnwindStack/` `GetCallerFrameAddress` / `__builtin_frame_address(0)`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmReadFp(): UInt64 {
    return unsafe { cj_read_fp() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmTlsBase(): UInt64 {
    return unsafe { cj_tls_base() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmManagedTls(): UInt64 {
    return unsafe { cj_get_managed_tls() }
}

// Fail closed on a broken runtime invariant, even before libc or TLS setup.
// Use the same terminal instructions as the context trampolines.
@When[arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func cjTrap(): Unit {
    while (true) { unsafe { asm("ud2", options(nostack)) } }
}

@When[arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func cjTrap(): Unit {
    while (true) { unsafe { asm("brk #1", options(nostack)) } }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuPause(): Unit {
    unsafe { cj_cpu_pause() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCpuTicks(): UInt64 {
    return unsafe { cj_cpu_ticks() }
}

// Address of one of 8 zero-initialized `.bss` root-pointer slots for CAS-based
// singleton initialization across L1-L4 packages (zero heap, race-free on x86_64/AArch64).
public const RT_ROOT_SLOT_LOADER: UInt64 = 0u64
public const RT_ROOT_SLOT_SYNC_POOL: UInt64 = 1u64
public const RT_ROOT_SLOT_EH_TABLE: UInt64 = 2u64
public const RT_ROOT_SLOT_SCHED_MGR: UInt64 = 3u64
public const RT_ROOT_SLOT_SIGNAL: UInt64 = 4u64
public const RT_ROOT_SLOT_CORE_API: UInt64 = 5u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmSchedHookCall(op: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, a3: UInt64): UInt64 {
    return unsafe { cj_sched_hook_call(op, a0, a1, a2, a3) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmCallFn3(fnAddr: UInt64, a0: UInt64, a1: UInt64, a2: UInt64): UInt64 {
    return unsafe { cj_call_fn3(fnAddr, a0, a1, a2) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmCallFn3WithTls(fnAddr: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, tls: UInt64): UInt64 {
    return unsafe { cj_call_fn3_with_tls(fnAddr, a0, a1, a2, tls) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSetSyncHookTable(table: UInt64): Unit {
    unsafe { cj_sync_set_hooks(table) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func asmSyncHookCall(index: UInt64, a0: UInt64, a1: UInt64, a2: UInt64): UInt64 {
    return unsafe { cj_sync_hook_call(index, a0, a1, a2) }
}

public const RT_ROOT_SLOT_EH_FRAMES: UInt64 = 7u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmRtRootSlot(idx: UInt64): CPointer<UInt64> {
    return unsafe { cj_rt_root_slot(idx) }
}

// Keep a compiler memory clobber on every operation. Match the out-of-line
// primitives: x86 TSO needs xchg for seq_cst stores, ARM uses LDAR/STLR.
// ARM fetch-add retains the baseline exclusive loop (no LSE requirement).
@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU32(ptr: CPointer<UInt32>, _: Int32): UInt32 {
    var value = 0u32
    unsafe { asm("mov {value:e}, [{ptr}]", value = out("reg") value, ptr = in("reg") ptr, options(nostack)) }
    return value
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU32(ptr: CPointer<UInt32>, _: Int32): UInt32 {
    var value = 0u32
    unsafe { asm("ldar {value:w}, [{ptr}]", value = out("reg") value, ptr = in("reg") ptr, options(nostack)) }
    return value
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    if (order == 5i32) {
        var word = val
        unsafe { asm("xchg [{ptr}], {word:e}", word = inout("reg") word, ptr = in("reg") ptr, options(nostack)) }
    } else {
        unsafe { asm("mov [{ptr}], {val:e}", val = in("reg") val, ptr = in("reg") ptr, options(nostack)) }
    }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, _: Int32): Unit {
    unsafe { asm("stlr {val:w}, [{ptr}]", val = in("reg") val, ptr = in("reg") ptr, options(nostack)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32 {
    return unsafe { cj_atomic_cas_u32(ptr, expected, desired) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    return unsafe { cj_atomic_xchg_u32(ptr, val) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = val
    unsafe { asm("lock xadd [{ptr}], {old:e}", old = inout("reg") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    var old = 0u32
    var next = 0u32
    var status = 0u32
    unsafe {
        asm("2: ldaxr {old:w}, [{ptr}]\nadd {next:w}, {old:w}, {val:w}\nstlxr {status:w}, {next:w}, [{ptr}]\ncbnz {status:w}, 2b",
            old = out("reg") old, next = out("reg") next, status = out("reg") status,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    return unsafe { cj_atomic_fetch_or_u32(ptr, val) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    return unsafe { cj_atomic_fetch_and_u32(ptr, val) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU64(ptr: CPointer<UInt64>, _: Int32): UInt64 {
    var value = 0u64
    unsafe { asm("mov {value}, [{ptr}]", value = out("reg") value, ptr = in("reg") ptr, options(nostack)) }
    return value
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicLoadU64(ptr: CPointer<UInt64>, _: Int32): UInt64 {
    var value = 0u64
    unsafe { asm("ldar {value}, [{ptr}]", value = out("reg") value, ptr = in("reg") ptr, options(nostack)) }
    return value
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    if (order == 5i32) {
        var word = val
        unsafe { asm("xchg [{ptr}], {word}", word = inout("reg") word, ptr = in("reg") ptr, options(nostack)) }
    } else {
        unsafe { asm("mov [{ptr}], {val}", val = in("reg") val, ptr = in("reg") ptr, options(nostack)) }
    }
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, _: Int32): Unit {
    unsafe { asm("stlr {val}, [{ptr}]", val = in("reg") val, ptr = in("reg") ptr, options(nostack)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return unsafe { cj_atomic_cas_u64(ptr, expected, desired) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicXchgU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    return unsafe { cj_atomic_xchg_u64(ptr, val) }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = val
    unsafe { asm("lock xadd [{ptr}], {old}", old = inout("reg") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    var old = 0u64
    var next = 0u64
    var status = 0u32
    unsafe {
        asm("2: ldaxr {old}, [{ptr}]\nadd {next}, {old}, {val}\nstlxr {status:w}, {next}, [{ptr}]\ncbnz {status:w}, 2b",
            old = out("reg") old, next = out("reg") next, status = out("reg") status,
            ptr = in("reg") ptr, val = in("reg") val, options(nostack))
    }
    return old
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchOrU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    return unsafe { cj_atomic_fetch_or_u64(ptr, val) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFetchAndU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    return unsafe { cj_atomic_fetch_and_u64(ptr, val) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceAcquire(): Unit {
    unsafe { cj_atomic_fence_acq() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceRelease(): Unit {
    unsafe { cj_atomic_fence_rel() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func asmAtomicFenceSeqCst(): Unit {
    unsafe { cj_atomic_fence_seqcst() }
}
