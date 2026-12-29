// Layer 3c (`rt_eh`): frame classification, one-step unwinding and catch entry.
//
// C++ anchors (compiled out when CJCJ_SELFHOST_EH=ON):
//   - `UnwindStack/MachineFrame.cpp`, `UnwindStack/UnwindContext.cpp` (whole files)
//   - `UnwindStack/StackInfo.cpp` (`AnalyseAndSetFrameType`, `IsN2CContext`)
//   - `StackManager.cpp` (`IsRuntimeFrame`, `IsInterpreterCodeAddr`)
//   - `ExceptionManager.cpp` (`BeginCatch`), `Exception.cpp` (`MRT_GetTopManagedPC`)
//
// The C++ names are linker aliases of the functions below, so a parameter called
// `self` is the C++ `this`, and predicates return 0 or 1 as a full register: C++
// reads a returned `bool` as a byte that holds exactly 0 or 1.
// Functions bound to C++ `void` methods return 0 as well: a `Unit` result is passed
// through a hidden first argument, which would displace `this`.
//
// `StackManager.cpp` binds one `EhFrameTable` before any runtime code runs. It holds
// the stub address ranges and the C++ services this file still needs. The offsets
// below are checked there with `static_assert`.
//
// None of these functions reaches a safepoint, so the raw exception reference that
// `ehBeginCatch` moves from the wrapper to its result cannot go stale in between.

package rt_eh

import rt_asm.{asmReadSp, asmRtRootSlot, asmStackPivotCall, RT_ROOT_SLOT_EH_FRAMES}
import rt_mem.{atomicLoadAcquireU64, rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}

// `EhFrameTable`
const FT_N2C: UInt64 = 0u64
const FT_EXCLUSIVE_FULL: UInt64 = 8u64
const FT_EXCLUSIVE: UInt64 = 16u64
const FT_C2N: UInt64 = 32u64
const FT_C2N_FAILURE: UInt64 = 48u64
const FT_STACK_GROW: UInt64 = 64u64
const FT_C2R: UInt64 = 80u64
const FT_SAFEPOINT: UInt64 = 96u64
const FT_RETURN_SAFEPOINT: UInt64 = 112u64
const FT_N2C_SLOT_OFFSET: UInt64 = 128u64
const FT_INTERP_START_PTR: UInt64 = 136u64
const FT_INTERP_END_PTR: UInt64 = 144u64
const FT_FN_IS_MANAGED: UInt64 = 152u64
const FT_FN_IS_C2I: UInt64 = 160u64
const FT_FN_IS_I2I: UInt64 = 168u64
const FT_FN_IS_I2N: UInt64 = 176u64
const FT_FN_RESOLVE_PROC: UInt64 = 184u64
const FT_FN_BAD_N2C_ORDER: UInt64 = 192u64
const FT_FN_EXCEPTION_WRAPPER: UInt64 = 200u64
const FT_FN_STACK_GUARD_RECOVER: UInt64 = 208u64

// `MachineFrame`, `FrameInfo` (its frame is at +8), `UnwindContext` (its info is at +8)
const MF_FA: UInt64 = 16u64
const MF_IP: UInt64 = 24u64
const FI_FRAME: UInt64 = 8u64
const FI_TYPE: UInt64 = 56u64
const FI_FUNC_DESC: UInt64 = 64u64
const UC_INFO: UInt64 = 8u64
const UC_STATUS: UInt64 = 88u64

// `FrameAddress`, `N2CSlotData`
const FA_CALLER: UInt64 = 0u64
const FA_RETURN: UInt64 = 8u64
const N2C_PC: UInt64 = 0u64
const N2C_FA: UInt64 = 8u64
const N2C_STATUS: UInt64 = 16u64

// `StackFrameStream`
const SS_N2C_COUNT: UInt64 = 0u64
const SS_LAST_TYPE: UInt64 = 16u64
const SS_RELIABLE_N2C: UInt64 = 32u64

// `ExceptionWrapper`
const EW_EXCEPTION_REF: UInt64 = 0u64
const EW_SOF_PC: UInt64 = 32u64
const EW_ADJUSTED_SIZE: UInt64 = 40u64
const EW_FATAL: UInt64 = 44u64
const EW_TYPE: UInt64 = 48u64
const EW_TOP_MANAGED_PC: UInt64 = 120u64

// `FrameType`
const FRAME_UNKNOWN: UInt32 = 0u32
const FRAME_MANAGED: UInt32 = 1u32
const FRAME_N2C: UInt32 = 2u32
const FRAME_C2N: UInt32 = 3u32
const FRAME_RUNTIME: UInt32 = 4u32
const FRAME_SAFEPOINT: UInt32 = 5u32
const FRAME_C2R: UInt32 = 6u32
const FRAME_NATIVE: UInt32 = 7u32
const FRAME_STACK_GROW: UInt32 = 8u32
const FRAME_EXCLUSIVE: UInt32 = 9u32
const FRAME_INTERPRETER: UInt32 = 10u32
const FRAME_INTERPRETER_C2I: UInt32 = 11u32
const FRAME_INTERPRETER_I2I: UInt32 = 12u32
const FRAME_INTERPRETER_I2N: UInt32 = 13u32
const FRAME_RETURN_SAFEPOINT: UInt32 = 14u32

// `UnwindContextStatus`
const STATUS_RELIABLE: UInt32 = 1u32
const STATUS_RISKY: UInt32 = 2u32

type EhHookFn = CFunc<(UInt64, UInt64) -> UInt64>

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehFrameTable(): UInt64 {
    return atomicLoadAcquireU64(asmRtRootSlot(RT_ROOT_SLOT_EH_FRAMES))
}

// Calls a C++ service on the current stack, below this frame. It must not park.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehHook(tbl: UInt64, slot: UInt64, arg: UInt64): UInt64 {
    if (tbl == 0u64) { return 0u64 }
    let fnAddr = rawReadU64(tbl + slot)
    if (fnAddr == 0u64) { return 0u64 }
    let fn = unsafe { CPointer<EhHookFn>(CPointer<UInt8>() + Int64(tbl + slot)).read() }
    let sp = (asmReadSp() - 128u64) & (!15u64)
    return asmStackPivotCall(sp, fn, arg, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehFlag(value: Bool): UInt64 {
    return if (value) { 1u64 } else { 0u64 }
}

// Return addresses inside a stub body are in (start, end].
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehInStub(tbl: UInt64, range: UInt64, ip: UInt64): Bool {
    if (tbl == 0u64) { return false }
    return ip > rawReadU64(tbl + range) && ip <= rawReadU64(tbl + range + 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsN2C(tbl: UInt64, ip: UInt64): Bool {
    if (tbl == 0u64) { return false }
    return ip == rawReadU64(tbl + FT_N2C) || ip == rawReadU64(tbl + FT_EXCLUSIVE_FULL)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsC2N(tbl: UInt64, ip: UInt64): Bool {
    return ehInStub(tbl, FT_C2N, ip) || ehInStub(tbl, FT_C2N_FAILURE, ip)
}

// The C2R range excludes both ends.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsC2R(tbl: UInt64, ip: UInt64): Bool {
    if (tbl == 0u64) { return false }
    return ip > rawReadU64(tbl + FT_C2R) && ip < rawReadU64(tbl + FT_C2R + 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsInterpreterPc(tbl: UInt64, pc: UInt64): Bool {
    if (tbl == 0u64) { return false }
    return rawReadU64(rawReadU64(tbl + FT_INTERP_START_PTR)) <= pc && pc < rawReadU64(rawReadU64(tbl + FT_INTERP_END_PTR))
}

// Any PC the managed-code index and the interpreter do not cover belongs to the runtime.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsRuntimePc(tbl: UInt64, pc: UInt64): Bool {
    if (tbl == 0u64 || pc == 0u64 || ehHook(tbl, FT_FN_IS_MANAGED, pc) != 0u64) {
        return false
    }
    return !ehIsInterpreterPc(tbl, pc)
}

// A return address can sit just past the end of the managed function that made the call.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehIsRuntimeReturn(tbl: UInt64, ip: UInt64): Bool {
    return ehIsRuntimePc(tbl, if (ip == 0u64) { 0u64 } else { ip - 1u64 })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehUnwindMachineFrame(frame: UInt64, caller: UInt64): Unit {
    let fa = rawReadU64(frame + MF_FA)
    let callerFa = rawReadU64(fa + FA_CALLER)
    let callerIp = rawReadU64(fa + FA_RETURN)
    rawWriteU64(caller + MF_FA, callerFa)
    rawWriteU64(caller + MF_IP, callerIp)
}

// Called once from a `StackManager.cpp` constructor.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehBindFrameTable(table: UInt64): UInt64 {
    rawWriteU64(unsafe { UInt64(asmRtRootSlot(RT_ROOT_SLOT_EH_FRAMES).toUIntNative()) }, table)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsN2C(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehIsN2C(ehFrameTable(), ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsC2N(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehIsC2N(ehFrameTable(), ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsC2R(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehIsC2R(ehFrameTable(), ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsExclusive(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehInStub(ehFrameTable(), FT_EXCLUSIVE, ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsStackGrow(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehInStub(ehFrameTable(), FT_STACK_GROW, ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsSafepoint(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehInStub(ehFrameTable(), FT_SAFEPOINT, ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsReturnSafepoint(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehInStub(ehFrameTable(), FT_RETURN_SAFEPOINT, ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsRuntime(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehIsRuntimeReturn(ehFrameTable(), ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsInterpreter(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehIsInterpreterPc(ehFrameTable(), ip))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsC2I(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehHook(ehFrameTable(), FT_FN_IS_C2I, ip) != 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsI2I(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehHook(ehFrameTable(), FT_FN_IS_I2I, ip) != 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsI2N(self: UInt64): UInt64 {
    let ip = rawReadU64(self + MF_IP)
    return ehFlag(ehHook(ehFrameTable(), FT_FN_IS_I2N, ip) != 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameIsAnchor(self: UInt64, anchorFa: UInt64): UInt64 {
    let fa = rawReadU64(self + MF_FA)
    return ehFlag(fa == 0u64 || rawReadU64(self + MF_IP) == 0u64 || anchorFa == fa)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehFrameUnwind(self: UInt64, caller: UInt64): UInt64 {
    ehUnwindMachineFrame(self, caller)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehPcIsRuntime(pc: UInt64): UInt64 {
    return ehFlag(ehIsRuntimePc(ehFrameTable(), pc))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehPcIsInterpreter(pc: UInt64): UInt64 {
    return ehFlag(ehIsInterpreterPc(ehFrameTable(), pc))
}

// An N2C stub saves the managed context it was entered from. The saved frame is used
// unless that context was reliable, in which case the frame-pointer chain is intact.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehContextUnwindN2C(self: UInt64, caller: UInt64): UInt64 {
    let frame = self + UC_INFO + FI_FRAME
    let callerFrame = caller + UC_INFO + FI_FRAME
    let slot = rawReadU64(frame + MF_FA) + rawReadU64(ehFrameTable() + FT_N2C_SLOT_OFFSET)
    if (rawReadU32(slot + N2C_STATUS) == STATUS_RELIABLE) {
        ehUnwindMachineFrame(frame, callerFrame)
    } else {
        let fa = rawReadU64(slot + N2C_FA)
        let pc = rawReadU64(slot + N2C_PC)
        rawWriteU64(callerFrame + MF_FA, fa)
        rawWriteU64(callerFrame + MF_IP, pc)
    }
    rawWriteU32(caller + UC_STATUS, STATUS_RELIABLE)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehContextUnwind(self: UInt64, caller: UInt64): UInt64 {
    if (rawReadU32(self + UC_INFO + FI_TYPE) == FRAME_N2C) {
        return ehContextUnwindN2C(self, caller)
    }
    ehUnwindMachineFrame(self + UC_INFO + FI_FRAME, caller + UC_INFO + FI_FRAME)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehContextEnterManaged(self: UInt64): UInt64 {
    let frame = self + UC_INFO + FI_FRAME
    rawWriteU64(frame + MF_IP, 0u64)
    rawWriteU64(frame + MF_FA, 0u64)
    rawWriteU32(self + UC_STATUS, STATUS_RELIABLE)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehContextEnterNative(self: UInt64, pc: UInt64, fa: UInt64): UInt64 {
    let frame = self + UC_INFO + FI_FRAME
    rawWriteU64(frame + MF_IP, pc)
    rawWriteU64(frame + MF_FA, fa)
    rawWriteU32(self + UC_STATUS, STATUS_RISKY)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamIsN2CContext(self: UInt64, context: UInt64): UInt64 {
    let frameType = rawReadU32(context + UC_INFO + FI_TYPE)
    return ehFlag(frameType == FRAME_N2C ||
        (frameType == FRAME_RUNTIME && rawReadU32(self + SS_LAST_TYPE) == FRAME_MANAGED))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehCheckN2CCallee(tbl: UInt64, last: UInt32): Unit {
    if (last != FRAME_UNKNOWN && last != FRAME_MANAGED && last != FRAME_NATIVE && last != FRAME_RUNTIME &&
        last != FRAME_RETURN_SAFEPOINT) {
        let _ = ehHook(tbl, FT_FN_BAD_N2C_ORDER, UInt64(last))
    }
}

// Frame type decided by the PC alone, or FRAME_UNKNOWN when the function descriptor
// has to decide. Stubs come first because the runtime range covers them too.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehStubFrameType(tbl: UInt64, ip: UInt64): UInt32 {
    if (ehInStub(tbl, FT_RETURN_SAFEPOINT, ip)) {
        return FRAME_RETURN_SAFEPOINT
    }
    if (ehInStub(tbl, FT_SAFEPOINT, ip)) {
        return FRAME_SAFEPOINT
    }
    if (ehIsC2R(tbl, ip)) {
        return FRAME_C2R
    }
    if (ehIsC2N(tbl, ip)) {
        return FRAME_C2N
    }
    if (ehInStub(tbl, FT_STACK_GROW, ip)) {
        return FRAME_STACK_GROW
    }
    if (ehInStub(tbl, FT_EXCLUSIVE, ip)) {
        return FRAME_EXCLUSIVE
    }
    if (ehIsRuntimeReturn(tbl, ip)) {
        return FRAME_RUNTIME
    }
    if (!ehIsInterpreterPc(tbl, ip)) {
        return FRAME_UNKNOWN
    }
    if (ehHook(tbl, FT_FN_IS_C2I, ip) != 0u64) {
        return FRAME_INTERPRETER_C2I
    }
    if (ehHook(tbl, FT_FN_IS_I2I, ip) != 0u64) {
        return FRAME_INTERPRETER_I2I
    }
    if (ehHook(tbl, FT_FN_IS_I2N, ip) != 0u64) {
        return FRAME_INTERPRETER_I2N
    }
    return FRAME_INTERPRETER
}

// `StackFrameStream::AnalyseAndSetFrameType`: every stack walk types its frames here.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamClassify(self: UInt64, context: UInt64): UInt64 {
    let info = context + UC_INFO
    let frame = info + FI_FRAME
    let ip = rawReadU64(frame + MF_IP)
    let tbl = ehFrameTable()
    let last = rawReadU32(self + SS_LAST_TYPE)
    if (ehIsN2C(tbl, ip)) {
        ehCheckN2CCallee(tbl, last)
        let slot = rawReadU64(frame + MF_FA) + rawReadU64(tbl + FT_N2C_SLOT_OFFSET)
        if (rawReadU32(slot + N2C_STATUS) == STATUS_RELIABLE) {
            rawWriteU8(self + SS_RELIABLE_N2C, 1u8)
        }
        rawWriteU32(info + FI_TYPE, FRAME_N2C)
    } else {
        let stubType = ehStubFrameType(tbl, ip)
        if (stubType == FRAME_UNKNOWN) {
            if (rawReadU8(self + SS_RELIABLE_N2C) != 0u8) {
                rawWriteU32(info + FI_TYPE, FRAME_RUNTIME)
            } else {
                let _ = ehHook(tbl, FT_FN_RESOLVE_PROC, info)
                let managed = rawReadU64(info + FI_FUNC_DESC) != 0u64
                rawWriteU32(info + FI_TYPE, if (managed) { FRAME_MANAGED } else { FRAME_NATIVE })
            }
            return 0u64
        }
        rawWriteU32(info + FI_TYPE, stubType)
        rawWriteU8(self + SS_RELIABLE_N2C, 0u8)
    }
    if (last != FRAME_UNKNOWN && ehStreamIsN2CContext(self, context) != 0u64) {
        rawWriteU32(self + SS_N2C_COUNT, rawReadU32(self + SS_N2C_COUNT) + 1u32)
    }
    return 0u64
}

// `ExceptionManager::BeginCatch`: a handler was reached. Restores the stack guard that a
// StackOverflowError expanded, then hands the pending exception to the handler.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehBeginCatch(unused: UInt64): UInt64 {
    let _ = unused
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    if (rawReadU64(wrapper + EW_SOF_PC) != 0u64) {
        let _ = ehHook(tbl, FT_FN_STACK_GUARD_RECOVER, 0u64)
        rawWriteU64(wrapper + EW_SOF_PC, 0u64)
        rawWriteU32(wrapper + EW_ADJUSTED_SIZE, 0u32)
    }
    rawWriteU8(wrapper + EW_FATAL, 0u8)
    rawWriteU32(wrapper + EW_TYPE, 0u32)
    let thrown = rawReadU64(wrapper + EW_EXCEPTION_REF)
    rawWriteU64(wrapper + EW_EXCEPTION_REF, 0u64)
    return thrown
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehTopManagedPc(): UInt64 {
    if (ehFrameTable() == 0u64) {
        let w = ehGetThreadWrapper()
        return if (w == 0u64) { 0u64 } else { rawReadU64(w + EH_SLOT_OFF_TOP_MANAGED_PC) }
    }
    return rawReadU64(ehHook(ehFrameTable(), FT_FN_EXCEPTION_WRAPPER, 0u64) + EW_TOP_MANAGED_PC)
}

// UnwindCApi.cpp saves N2CSlotData immediately below the SysV frame
// pointer or immediately above the AArch64 frame record.
@When[arch == "aarch64"]
const N2C_SLOT_DELTA: UInt64 = 16u64
@When[arch != "aarch64"]
const N2C_SLOT_DELTA: UInt64 = 0xffff_ffff_ffff_ffe8u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehUpdateContext(ctx: UInt64, pc: UInt64, fa: UInt64, status: UInt32): UInt64 {
    let frame = ctx + UC_INFO + FI_FRAME
    rawWriteU64(frame + MF_IP, pc)
    rawWriteU64(frame + MF_FA, fa)
    rawWriteU32(ctx + UC_STATUS, status)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehExchangeN2C(ctx: UInt64, fa: UInt64, save: Bool): UInt64 {
    let slot = fa + N2C_SLOT_DELTA
    if (save) {
        let frame = ctx + UC_INFO + FI_FRAME
        rawWriteU64(slot + N2C_PC, rawReadU64(frame + MF_IP))
        rawWriteU64(slot + N2C_FA, rawReadU64(frame + MF_FA))
        rawWriteU32(slot + N2C_STATUS, rawReadU32(ctx + UC_STATUS))
        return ehContextEnterManaged(ctx)
    }
    return ehUpdateContext(ctx, rawReadU64(slot + N2C_PC), rawReadU64(slot + N2C_FA), rawReadU32(slot + N2C_STATUS))
}
