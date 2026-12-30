// Layer 3c (`rt_eh`): throwing an exception and walking the stack it leaves.
//
// C++ anchors (compiled out when CJCJ_SELFHOST_EH=ON):
//   - `ExceptionManager.cpp` (`ThrowException`), `CompilerCalls.cpp` (`MCC_ThrowException`)
//   - `Exception/ExceptionCApi.cpp` (whole file: `MRT_ThrowPendingException`)
//   - `Exception/Exception.cpp` (`ExceptionHandling`: frame processing and return redirection)
//   - `UnwindStack/EhStackInfo.cpp`, `UnwindStack/PrintStackInfo.cpp` (whole files)
//   - `UnwindStack/StackInfo.cpp` (`CheckTopUnwindContextAndInit`, `ExtractLiteFrameInfoFromStack`;
//     the rest of the file is in `stack_stream.cj`)
//
// The conventions are those of `frame_unwind.cj`: `self` is the C++ `this`, C++ `void`
// maps to a `UInt64` result, and the offsets are checked in `EhFrameTable.cpp`.
//
// C++ still owns the storage: the `std::vector`s in `StackInfo` and `ExceptionWrapper`
// grow through services of `EhFrameTable`, and `ehThrowObject` reaches `ehDispatch`
// through one that keeps an `EHStackInfo` on the C++ stack. A walk therefore crosses
// these functions, which works because every one of them keeps a frame pointer.
//
// Nothing here reaches a safepoint, so the raw exception reference cannot go stale
// between the throw stub and the wrapper, which the collector scans.

package rt_eh

import rt_asm.{asmReadFp, asmReadSp, asmStackPivotCall}
import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}

// `EhFrameTable`, continued
const FT_RESTORE_CONTEXT: UInt64 = 216u64
const FT_FN_CALLER_SP: UInt64 = 224u64
const FT_FN_THREAD_CONTEXT: UInt64 = 232u64
const FT_FN_ON_ITERATION: UInt64 = 240u64
const FT_FN_PUSH_FRAME: UInt64 = 248u64
const FT_FN_THROW_OWNER: UInt64 = 256u64
const FT_FN_REPORT: UInt64 = 264u64
const FT_FN_CLEAR_EH_FRAMES: UInt64 = 272u64
const FT_FN_DISPATCH: UInt64 = 280u64
const FT_FN_PUSH_EH_FRAME: UInt64 = 288u64
const FT_FN_PUSH_INTERPRETER_FRAME: UInt64 = 296u64
const FT_FN_PENDING_WRAPPER: UInt64 = 304u64
const FT_FN_GROW_LITE: UInt64 = 312u64
const FT_FN_INTERPRETER_LITE: UInt64 = 320u64

// `EhReport`
const REPORT_NO_MANAGED_FRAME: UInt64 = 0u64
const REPORT_PENDING: UInt64 = 1u64
const REPORT_TWO_PENDING: UInt64 = 2u64
const REPORT_INTERPRETER_ORDER: UInt64 = 3u64
const REPORT_LITE_FRAME_TYPE: UInt64 = 4u64

const MF_SP: UInt64 = 8u64
const FI_START_PROC: UInt64 = 40u64
const FI_LSDA: UInt64 = 48u64
const FI_BYTES: UInt64 = 72u64
const UC_ANCHOR: UInt64 = 80u64
const SS_ANCHOR: UInt64 = 8u64
const SS_TOP_CONTEXT: UInt64 = 24u64
const SS_CURRENT: UInt64 = 40u64

// `StackInfo`: a vtable pointer, then the `StackFrameStream` base
const SI_STREAM: UInt64 = 8u64
const SI_OWNER: UInt64 = 488u64
const SI_STACK: UInt64 = 496u64

const EW_IS_CAUGHT: UInt64 = 8u64
const EW_TYPE_INDEX: UInt64 = 12u64
const EW_LANDING_PAD: UInt64 = 16u64

// `ScanResult`
const SR_TYPE_INDEX: UInt64 = 0u64
const SR_LANDING_PAD: UInt64 = 8u64
const SR_IS_CAUGHT: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehHook2(tbl: UInt64, slot: UInt64, arg0: UInt64, arg1: UInt64): UInt64 {
    if (tbl == 0u64) { return 0u64 }
    let fnAddr = rawReadU64(tbl + slot)
    if (fnAddr == 0u64) { return 0u64 }
    let fn = unsafe { CPointer<EhHookFn>(CPointer<UInt8>() + Int64(tbl + slot)).read() }
    let sp = (asmReadSp() - 128u64) & (!15u64)
    return asmStackPivotCall(sp, fn, arg0, arg1)
}

// Starts a walk at the caller of the function whose frame pointer is `fp`, unless the
// thread left managed code through a stub that recorded where to start.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehSeedTop(stream: UInt64, context: UInt64, fp: UInt64): Unit {
    let info = context + UC_INFO
    let frame = info + FI_FRAME
    var source = rawReadU64(stream + SS_TOP_CONTEXT)
    if (source == 0u64) {
        source = ehHook(ehFrameTable(), FT_FN_THREAD_CONTEXT, 0u64)
        if (rawReadU32(source + UC_STATUS) == STATUS_RELIABLE) {
            rawWriteU64(frame + MF_IP, rawReadU64(fp + FA_RETURN))
            rawWriteU64(frame + MF_FA, rawReadU64(fp + FA_CALLER))
            rawWriteU32(info + FI_TYPE, FRAME_RUNTIME)
            rawWriteU32(context + UC_STATUS, STATUS_RELIABLE)
            return
        }
    }
    let sourceInfo = source + UC_INFO
    let sourceFrame = sourceInfo + FI_FRAME
    rawWriteU64(frame + MF_SP, rawReadU64(sourceFrame + MF_SP))
    rawWriteU64(frame + MF_FA, rawReadU64(sourceFrame + MF_FA))
    rawWriteU64(frame + MF_IP, rawReadU64(sourceFrame + MF_IP))
    rawWriteU64(info + FI_START_PROC, rawReadU64(sourceInfo + FI_START_PROC))
    rawWriteU64(info + FI_LSDA, rawReadU64(sourceInfo + FI_LSDA))
    rawWriteU32(info + FI_TYPE, rawReadU32(sourceInfo + FI_TYPE))
    rawWriteU64(info + FI_FUNC_DESC, rawReadU64(sourceInfo + FI_FUNC_DESC))
    rawWriteU64(context + UC_ANCHOR, rawReadU64(source + UC_ANCHOR))
    rawWriteU32(context + UC_STATUS, rawReadU32(source + UC_STATUS))
}

// `StackFrameStream::CheckTopUnwindContextAndInit`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamTop(self: UInt64, context: UInt64): UInt64 {
    ehSeedTop(self, context, asmReadFp())
    return 0u64
}

// Replaces a context by its caller's. The caller's function is not resolved yet, so
// what the callee's classification left behind has to go.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehStepToCaller(tbl: UInt64, context: UInt64): UInt64 {
    let info = context + UC_INFO
    let callerSp = ehHook(tbl, FT_FN_CALLER_SP, info)
    rawWriteU32(context + UC_STATUS, 0u32)
    let advanced = ehContextUnwind(context, context)
    rawWriteU64(info + FI_FRAME + MF_SP, callerSp)
    rawWriteU64(info + FI_START_PROC, 0u64)
    rawWriteU64(info + FI_LSDA, 0u64)
    rawWriteU32(info + FI_TYPE, FRAME_UNKNOWN)
    rawWriteU64(info + FI_FUNC_DESC, 0u64)
    rawWriteU64(context + UC_ANCHOR, 0u64)
    return advanced
}

// Collects frames into `StackInfo::stack`. A throw keeps every frame and stops at the
// first managed-to-native boundary; a stack trace keeps the frames that have source.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehWalk(self: UInt64, isThrow: Bool, fp: UInt64): Unit {
    let tbl = ehFrameTable()
    let stream = self + SI_STREAM
    let context = stream + SS_CURRENT
    let info = context + UC_INFO
    let owner = rawReadU64(self + SI_OWNER)
    let anchor = rawReadU64(stream + SS_ANCHOR)
    ehSeedTop(stream, context, fp)
    var steps: UInt64 = 0u64
    while (steps < EH_MAX_TRANSFER_STEPS && ehFrameIsAnchor(info + FI_FRAME, anchor) == 0u64) {
        let curFa = rawReadU64(info + FI_FRAME + MF_FA)
        let _ = ehStreamClassify(stream, context)
        let frameType = rawReadU32(info + FI_TYPE)
        if (owner != 0u64 && frameType == FRAME_MANAGED) {
            let _ = ehHook2(tbl, FT_FN_ON_ITERATION, owner, info)
        }
        if (isThrow && rawReadU32(stream + SS_N2C_COUNT) == 1u32) {
            return
        }
        if (isThrow || frameType == FRAME_MANAGED || frameType == FRAME_INTERPRETER) {
            let _ = ehHook2(tbl, FT_FN_PUSH_FRAME, self + SI_STACK, info)
        }
        rawWriteU32(stream + SS_LAST_TYPE, frameType)
        let _ = ehStepToCaller(tbl, context)
        let nextFa = rawReadU64(info + FI_FRAME + MF_FA)
        if (frameType != FRAME_N2C && (nextFa <= curFa || (nextFa & 7u64) != 0u64)) {
            break
        }
        steps += 1u64
    }
}

// `EHStackInfo::FillInStackTrace`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehWalkThrow(self: UInt64): UInt64 {
    ehWalk(self, true, asmReadFp())
    return 0u64
}

// `PrintStackInfo::FillInStackTrace`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehWalkPrint(self: UInt64): UInt64 {
    ehWalk(self, false, asmReadFp())
    return 0u64
}

// `StackInfo::ExtractLiteFrameInfoFromStack`: appends {ip, entry PC, descriptor} per frame.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehLiteFrames(self: UInt64, lite: UInt64, steps: UInt64): UInt64 {
    let tbl = ehFrameTable()
    let end = rawReadU64(self + SI_STACK + 8u64)
    var info = rawReadU64(self + SI_STACK)
    var left = steps
    while (info != end && left != 0u64) {
        let frameType = rawReadU32(info + FI_TYPE)
        if (frameType == FRAME_MANAGED) {
            let triple = ehHook2(tbl, FT_FN_GROW_LITE, lite, 3u64)
            rawWriteU64(triple, rawReadU64(info + FI_FRAME + MF_IP))
            rawWriteU64(triple + 8u64, rawReadU64(info + FI_START_PROC))
            rawWriteU64(triple + 16u64, rawReadU64(info + FI_FUNC_DESC))
        } else if (frameType == FRAME_INTERPRETER) {
            let _ = ehHook2(tbl, FT_FN_INTERPRETER_LITE, lite, info)
        } else {
            let _ = ehHook(tbl, FT_FN_REPORT, REPORT_LITE_FRAME_TYPE)
        }
        info = info + FI_BYTES
        left = left - 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehMarkCaught(wrapper: UInt64, typeIndex: UInt32, landingPad: UInt64): Unit {
    rawWriteU8(wrapper + EW_IS_CAUGHT, 1u8)
    rawWriteU32(wrapper + EW_TYPE_INDEX, typeIndex)
    rawWriteU64(wrapper + EW_LANDING_PAD, landingPad)
}

// Finds the frame that handles the pending exception, or the outermost one that has to be
// left, and redirects the runtime's return into managed code to `RestoreContextForEH`.
// `stack` is an empty `EHStackInfo`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDispatch(stack: UInt64, wrapper: UInt64): UInt64 {
    let tbl = ehFrameTable()
    rawWriteU64(stack + SI_OWNER, ehHook(tbl, FT_FN_THROW_OWNER, 0u64))
    ehWalk(stack, true, asmReadFp())

    let end = rawReadU64(stack + SI_STACK + 8u64)
    var info = rawReadU64(stack + SI_STACK)
    var lastManaged = 0u64
    var lastRuntime = 0u64
    var caught = false
    while (info != end && !caught) {
        let frameType = rawReadU32(info + FI_TYPE)
        if (frameType == FRAME_MANAGED) {
            lastManaged = info
            let scan = ehHook2(tbl, FT_FN_PUSH_EH_FRAME, wrapper, info)
            caught = rawReadU8(scan + SR_IS_CAUGHT) != 0u8
            if (caught) {
                ehMarkCaught(wrapper, rawReadU32(scan + SR_TYPE_INDEX), rawReadU64(scan + SR_LANDING_PAD))
            }
        } else if (frameType == FRAME_INTERPRETER) {
            lastManaged = info
            caught = true
            ehMarkCaught(wrapper, 0u32, ehHook2(tbl, FT_FN_PUSH_INTERPRETER_FRAME, wrapper, info))
        } else if (frameType == FRAME_INTERPRETER_C2I || frameType == FRAME_INTERPRETER_I2I ||
            frameType == FRAME_INTERPRETER_I2N) {
            let _ = ehHook(tbl, FT_FN_REPORT, REPORT_INTERPRETER_ORDER)
        } else {
            lastRuntime = info
        }
        info = info + FI_BYTES
    }
    if (lastManaged == 0u64) {
        let _ = ehHook(tbl, FT_FN_REPORT, REPORT_NO_MANAGED_FRAME)
        return 0u64
    }
    if (!caught) {
        let outermost = rawReadU64(lastManaged + FI_FRAME + MF_FA)
        rawWriteU64(wrapper + EW_LANDING_PAD, rawReadU64(outermost + FA_RETURN))
    }
    let returnSlot = rawReadU64(lastRuntime + FI_FRAME + MF_FA) + FA_RETURN
    rawWriteU64(wrapper + EW_TOP_MANAGED_PC, rawReadU64(returnSlot))
    rawWriteU64(returnSlot, rawReadU64(tbl + FT_RESTORE_CONTEXT))
    return 0u64
}

// `ExceptionWrapper::Reset`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehResetWrapper(tbl: UInt64, wrapper: UInt64): Unit {
    rawWriteU8(wrapper + EW_IS_CAUGHT, 0u8)
    rawWriteU32(wrapper + EW_TYPE_INDEX, 0u32)
    rawWriteU64(wrapper + EW_LANDING_PAD, 0u64)
    let _ = ehHook(tbl, FT_FN_CLEAR_EH_FRAMES, wrapper)
    rawWriteU64(wrapper + EW_TOP_MANAGED_PC, 0u64)
}

// `MCC_ThrowException`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehThrowObject(exception: UInt64): UInt64 {
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    if (rawReadU64(wrapper + EW_EXCEPTION_REF) != 0u64) {
        let _ = ehHook(tbl, FT_FN_REPORT, REPORT_TWO_PENDING)
    }
    // A local finalizer cannot replace the exception driving its unwind.
    ehResetWrapper(tbl, wrapper)
    rawWriteU64(wrapper + EW_EXCEPTION_REF, exception)
    let _ = ehHook2(tbl, FT_FN_DISPATCH, wrapper, 1u64)
    return 0u64
}

// `ExceptionManager::ThrowException`, which takes the reference by address.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehThrowSlot(exceptionSlot: UInt64): UInt64 {
    return ehThrowObject(rawReadU64(exceptionSlot))
}

// `MRT_ThrowPendingException`: rethrows what a managed callee of native code left pending.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehThrowPending(unused: UInt64): UInt64 {
    let _ = unused
    let tbl = ehFrameTable()
    if (tbl == 0u64) {
        return 0u64
    }
    let wrapper = ehHook(tbl, FT_FN_PENDING_WRAPPER, 0u64)
    if (wrapper == 0u64 || rawReadU64(wrapper + EW_EXCEPTION_REF) == 0u64) {
        return 0u64
    }
    if (rawReadU64(wrapper + EW_SOF_PC) == 0u64) {
        let _ = ehHook(tbl, FT_FN_REPORT, REPORT_PENDING)
    }
    ehResetWrapper(tbl, wrapper)
    let _ = ehHook2(tbl, FT_FN_DISPATCH, wrapper, 0u64)
    return 0u64
}
