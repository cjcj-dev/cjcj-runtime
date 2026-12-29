// Layer 3c (`rt_eh`): the frame stream, decoded stack traces, and the exceptions that the
// runtime itself raises.
//
// C++ anchors (compiled out when CJCJ_SELFHOST_EH=ON):
//   - `UnwindStack/StackInfo.cpp` (whole file)
//   - `ExceptionManager.cpp` (`OutOfMemory`, `LocalRegionOutOfMemory`, `StackOverflow`,
//     `IncompatiblePackageExpection`, `ThrowImplicitException`, `DumpException`)
//   - `CompilerCalls.cpp` (`MCC_ThrowStackOverflowError`)
//
// The conventions are those of `frame_unwind.cj`. C++ services still decode stack maps, own the
// containers and strings, write the log, and enter the managed raiser.

package rt_eh

import rt_asm.asmReadFp
import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}

// `EhFrameTable`, continued
const FT_FN_RECORD_MANAGED: UInt64 = 328u64
const FT_FN_RECORD_STUB: UInt64 = 336u64
const FT_FN_RECORD_CALLEE_SAVED: UInt64 = 344u64
const FT_FN_CHECK_ROOTS: UInt64 = 352u64
const FT_FN_PUSH_ELEMENT: UInt64 = 360u64
const FT_FN_POP_ELEMENT: UInt64 = 368u64
const FT_FN_META_OPEN: UInt64 = 376u64
const FT_FN_META_BIND: UInt64 = 384u64
const FT_FN_META_LINE: UInt64 = 392u64
const FT_FN_META_NAMES: UInt64 = 400u64
const FT_FN_META_CLOSE: UInt64 = 408u64
const FT_FN_META_INTERPRETER: UInt64 = 416u64
const FT_FN_BAD_LITE_SIZE: UInt64 = 424u64
const FT_FN_RAISER: UInt64 = 432u64
const FT_FN_SET_STACK_GROW: UInt64 = 440u64
const FT_FN_CALL_RAISER: UInt64 = 448u64
const FT_FN_SET_MESSAGE: UInt64 = 456u64
const FT_FN_OOM_DUMP: UInt64 = 464u64
const FT_FN_RECORD_LITE: UInt64 = 472u64
const FT_FN_GUARD_EXPAND: UInt64 = 480u64
const FT_FN_ADJUSTED_SIZE: UInt64 = 488u64
const FT_FN_SOF_REENTERED: UInt64 = 496u64
const FT_FN_DUMP_LOCK: UInt64 = 504u64
const FT_FN_DUMP_LINE: UInt64 = 512u64
const FT_FN_DUMP_FRAME: UInt64 = 520u64
const FT_FN_TRACE_OPEN: UInt64 = 528u64
const FT_FN_TRACE_CLOSE: UInt64 = 536u64
const FT_FN_NO_PENDING: UInt64 = 544u64
const FT_FN_DISPATCH_UNCAUGHT: UInt64 = 552u64

// `StackFrameStream`, continued. `RegSlotsMap` is {allRegistersSaved, addrMap[33], isRecorded[33]}.
const SS_UPDATE_MAP: UInt64 = 33u64
const SS_DONE: UInt64 = 136u64
const SS_REG_MAP: UInt64 = 144u64
const SS_FRAMES: UInt64 = 456u64
const SS_FRAME_POINTERS: UInt64 = 464u64
const SS_INDEX: UInt64 = 472u64
const RM_ADDR: UInt64 = 8u64
const RM_RECORDED: UInt64 = 272u64
const RM_BYTES: UInt64 = 312u64
const RM_COUNT: UInt64 = 33u64

// `ExceptionWrapper`, continued
const EW_THROWING_OOM: UInt64 = 24u64
const EW_LITE_FRAMES: UInt64 = 80u64
const EW_MESSAGE: UInt64 = 104u64
const EW_MESSAGE_LENGTH: UInt64 = 112u64

// `ExceptionWrapper::ExceptionType`
const EXCEPTION_OUT_OF_MEMORY: UInt32 = 1u32
const EXCEPTION_STACK_OVERFLOW: UInt32 = 2u32
const EXCEPTION_INCOMPATIBLE_PACKAGE: UInt32 = 4u32
const EXCEPTION_LOCAL_REGION_OUT_OF_MEMORY: UInt32 = 5u32

// `ExceptionManager::ImplicitExceptionType`
const RAISE_OOM: UInt64 = 0u64
const RAISE_STACK_OVERFLOW: UInt64 = 1u64
const RAISE_OOM_RECURSION: UInt64 = 2u64
const RAISE_INCOMPATIBLE_PACKAGE: UInt64 = 3u64
const RAISE_LOCAL_REGION_OOM: UInt64 = 4u64

// `StackTraceElement`: three `CString`s, then the line number, which is -1 for a hidden frame
const STE_LINE: UInt64 = 72u64
const STE_BYTES: UInt64 = 80u64
const LINE_HIDDEN: UInt64 = 0xFFFFFFFFFFFFFFFFu64

// `SofStackFlag`
const SOF_TOP_FOLDED: UInt64 = 1u64
const SOF_BOTTOM_FOLDED: UInt64 = 2u64

// A lite frame is {ip, entry PC, descriptor}
const LITE_BYTES: UInt64 = 24u64

// The lines of `EhRaiseServices::DumpLine`
const DUMP_HEADER: UInt64 = 0u64
const DUMP_NO_TRACE: UInt64 = 1u64
const DUMP_CLASS_NAME: UInt64 = 2u64
const DUMP_MESSAGE: UInt64 = 3u64
const DUMP_NEWLINE: UInt64 = 4u64
const DUMP_FOLDED: UInt64 = 5u64

// `FrameInfo::operator=`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehCopyFrameInfo(target: UInt64, source: UInt64): Unit {
    let to = target + FI_FRAME
    let from = source + FI_FRAME
    rawWriteU64(to + MF_SP, rawReadU64(from + MF_SP))
    rawWriteU64(to + MF_FA, rawReadU64(from + MF_FA))
    rawWriteU64(to + MF_IP, rawReadU64(from + MF_IP))
    rawWriteU64(target + FI_START_PROC, rawReadU64(source + FI_START_PROC))
    rawWriteU64(target + FI_LSDA, rawReadU64(source + FI_LSDA))
    rawWriteU32(target + FI_TYPE, rawReadU32(source + FI_TYPE))
    rawWriteU64(target + FI_FUNC_DESC, rawReadU64(source + FI_FUNC_DESC))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehResetRegisterMap(map: UInt64): Unit {
    var offset = 0u64
    while (offset != RM_BYTES) {
        rawWriteU64(map + offset, 0u64)
        offset = offset + 8u64
    }
}

// `StackFrameStream::GetAnchorFAFromMutatorContext`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamThreadAnchor(self: UInt64): UInt64 {
    let _ = self
    return rawReadU64(ehHook(ehFrameTable(), FT_FN_THREAD_CONTEXT, 0u64) + UC_ANCHOR)
}

// `StackFrameStream::UpdateRegisterMap`: publishes where a frame saved registers for its caller.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamUpdateMap(self: UInt64, info: UInt64): UInt64 {
    if (rawReadU8(self + SS_UPDATE_MAP) == 0u8) {
        return 0u64
    }
    let tbl = ehFrameTable()
    let map = self + SS_REG_MAP
    let fa = rawReadU64(info + FI_FRAME + MF_FA)
    let frameType = rawReadU32(info + FI_TYPE)
    if (frameType == FRAME_MANAGED) {
        let _ = ehHook2(tbl, FT_FN_RECORD_MANAGED, map, info)
    } else if (frameType == FRAME_SAFEPOINT || frameType == FRAME_STACK_GROW) {
        let _ = ehHook2(tbl, FT_FN_RECORD_STUB, map, fa)
    } else if (frameType == FRAME_RETURN_SAFEPOINT) {
        // Same save area as a safepoint, but the returned frame is gone: the caller is an
        // ordinary call.
        let _ = ehHook2(tbl, FT_FN_RECORD_STUB, map, fa)
        rawWriteU8(map, 0u8)
    } else if (frameType == FRAME_C2R || frameType == FRAME_C2N || frameType == FRAME_EXCLUSIVE ||
        frameType == FRAME_INTERPRETER_C2I) {
        let _ = ehHook2(tbl, FT_FN_RECORD_CALLEE_SAVED, map, fa)
    } else {
        // N2C and entry frames drop the map.
        ehResetRegisterMap(map)
    }
    return 0u64
}

// `StackFrameStream::CheckRegisterRoots`: only the managed caller of a full-save stub may keep
// GC references in registers.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamCheckRoots(self: UInt64): UInt64 {
    let info = self + SS_CURRENT + UC_INFO
    if (rawReadU8(self + SS_UPDATE_MAP) != 0u8 && rawReadU32(info + FI_TYPE) == FRAME_MANAGED &&
        rawReadU8(self + SS_REG_MAP) == 0u8) {
        let _ = ehHook(ehFrameTable(), FT_FN_CHECK_ROOTS, info)
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehStreamIsRecorded(self: UInt64): Bool {
    return rawReadU64(self + SS_FRAMES) != 0u64 || rawReadU64(self + SS_FRAME_POINTERS) != 0u64
}

// Loads frame `SS_INDEX` of the recorded frames, or ends the stream.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehStreamLoadRecorded(self: UInt64): Unit {
    let index = rawReadU64(self + SS_INDEX)
    let frames = rawReadU64(self + SS_FRAMES)
    var info = 0u64
    if (frames != 0u64) {
        let slot = rawReadU64(frames) + index * FI_BYTES
        info = if (slot == rawReadU64(frames + 8u64)) { 0u64 } else { slot }
    } else {
        let pointers = rawReadU64(self + SS_FRAME_POINTERS)
        let slot = rawReadU64(pointers) + index * 8u64
        info = if (slot == rawReadU64(pointers + 8u64)) { 0u64 } else { rawReadU64(slot) }
    }
    if (info == 0u64) {
        rawWriteU8(self + SS_DONE, 1u8)
        return
    }
    rawWriteU8(self + SS_DONE, 0u8)
    ehCopyFrameInfo(self + SS_CURRENT + UC_INFO, info)
    let _ = ehStreamCheckRoots(self)
}

// Ends the stream at its anchor, or classifies the frame it stands on.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehStreamSettle(self: UInt64): Unit {
    let context = self + SS_CURRENT
    if (ehFrameIsAnchor(context + UC_INFO + FI_FRAME, rawReadU64(self + SS_ANCHOR)) != 0u64) {
        rawWriteU8(self + SS_DONE, 1u8)
        return
    }
    rawWriteU8(self + SS_DONE, 0u8)
    let _ = ehStreamClassify(self, context)
    let _ = ehStreamCheckRoots(self)
}

// `StackFrameStream::Start`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamStart(self: UInt64): UInt64 {
    if (ehStreamIsRecorded(self)) {
        ehStreamLoadRecorded(self)
        return 0u64
    }
    ehSeedTop(self, self + SS_CURRENT, asmReadFp())
    ehStreamSettle(self)
    return 0u64
}

// `StackFrameStream::Next`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamNext(self: UInt64): UInt64 {
    if (rawReadU8(self + SS_DONE) != 0u8) {
        return 0u64
    }
    let context = self + SS_CURRENT
    let _ = ehStreamUpdateMap(self, context + UC_INFO)
    if (ehStreamIsRecorded(self)) {
        rawWriteU64(self + SS_INDEX, rawReadU64(self + SS_INDEX) + 1u64)
        ehStreamLoadRecorded(self)
        return 0u64
    }
    rawWriteU32(self + SS_LAST_TYPE, rawReadU32(context + UC_INFO + FI_TYPE))
    if (ehStepToCaller(ehFrameTable(), context) == 0u64) {
        rawWriteU8(self + SS_DONE, 1u8)
        return 0u64
    }
    ehStreamSettle(self)
    return 0u64
}

// `StackFrameStream::Rebase`: the stack moved by `offset`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStreamRebase(self: UInt64, offset: UInt64): UInt64 {
    let anchor = rawReadU64(self + SS_ANCHOR)
    if (anchor != 0u64) {
        rawWriteU64(self + SS_ANCHOR, anchor + offset)
    }
    if (rawReadU8(self + SS_DONE) != 0u8) {
        return 0u64
    }
    let frame = self + SS_CURRENT + UC_INFO + FI_FRAME
    rawWriteU64(frame + MF_FA, rawReadU64(frame + MF_FA) + offset)
    let sp = rawReadU64(frame + MF_SP)
    if (sp != 0u64) {
        rawWriteU64(frame + MF_SP, sp + offset)
    }
    let map = self + SS_REG_MAP
    var register = 0u64
    while (register != RM_COUNT) {
        let slot = map + RM_ADDR + register * 8u64
        let address = rawReadU64(slot)
        if (rawReadU8(map + RM_RECORDED + register) != 0u8 && address != 0u64) {
            rawWriteU64(slot, address + offset)
        }
        register = register + 1u64
    }
    return 0u64
}

// `StackInfo::ProcessOnIteration`. It only runs the iteration barrier and never starts processing:
// a diagnostic walk of another thread must not advance that thread's epoch.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStackOnIteration(self: UInt64, info: UInt64): UInt64 {
    let owner = rawReadU64(self + SI_OWNER)
    if (owner != 0u64 && rawReadU32(info + FI_TYPE) == FRAME_MANAGED) {
        let _ = ehHook2(ehFrameTable(), FT_FN_ON_ITERATION, owner, info)
    }
    return 0u64
}

// `StackInfo::GetStackTraceByLiteFrameInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDescribeLite(ip: UInt64, startPc: UInt64, desc: UInt64, element: UInt64): UInt64 {
    let tbl = ehFrameTable()
    let meta = ehHook2(tbl, FT_FN_META_OPEN, ip, startPc)
    if (desc == 0u64) {
        let _ = ehHook2(tbl, FT_FN_META_INTERPRETER, meta, element)
    } else if (ehHook2(tbl, FT_FN_META_BIND, meta, desc) != 0u64) {
        // The constructor and `fillInStackTrace` frames of the exception itself
        rawWriteU64(element + STE_LINE, LINE_HIDDEN)
    } else {
        rawWriteU64(element + STE_LINE, ehHook(tbl, FT_FN_META_LINE, meta))
        let _ = ehHook2(tbl, FT_FN_META_NAMES, meta, element)
    }
    let _ = ehHook(tbl, FT_FN_META_CLOSE, meta)
    return 0u64
}

// Splits the lite frames into whole triples and returns the end of the last one. Stack overflow
// folding appends one more word, a `SofStackFlag`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehLiteEnd(lite: UInt64): UInt64 {
    let begin = rawReadU64(lite)
    let end = rawReadU64(lite + 8u64)
    var cursor = begin
    if (begin != 0u64 && begin <= end) {
        var len = end - begin
        while (len >= LITE_BYTES && end >= LITE_BYTES && cursor <= end - LITE_BYTES) {
            cursor = cursor + LITE_BYTES
            len = len - LITE_BYTES
        }
    }
    return cursor
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehLiteVectorEnd(lite: UInt64): UInt64 {
    return ehLiteEnd(lite)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehTraceVectorEnd(trace: UInt64): UInt64 {
    if (trace == 0u64) {
        return 0u64
    }
    let begin = rawReadU64(trace)
    let last = rawReadU64(trace + 8u64)
    if (begin == 0u64 || begin > last) {
        return begin
    }
    var cursor = begin
    var len = last - begin
    while (len >= STE_BYTES && last >= STE_BYTES && cursor <= last - STE_BYTES) {
        cursor = cursor + STE_BYTES
        len = len - STE_BYTES
    }
    return cursor
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehTraceVectorIsEmpty(trace: UInt64): Bool {
    if (trace == 0u64) {
        return true
    }
    let begin = rawReadU64(trace)
    let last = rawReadU64(trace + 8u64)
    return begin == 0u64 || begin >= last
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehShouldDispatchUncaught(hasHandler: UInt64): Bool {
    return hasHandler != 0u64
}

// `StackInfo::GetStackTraceByLiteFrameInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDescribeLiteFrames(lite: UInt64, elements: UInt64): UInt64 {
    let tbl = ehFrameTable()
    let begin = rawReadU64(lite)
    let limit = rawReadU64(lite + 8u64)
    if (begin != 0u64 && begin <= limit) {
        let end = ehLiteEnd(lite)
        let rest = limit - end
        if (rest != 0u64) {
            let flag = if (rest == 8u64) { rawReadU64(end) } else { 0u64 }
            if (flag != SOF_TOP_FOLDED && flag != SOF_BOTTOM_FOLDED) {
                let _ = ehHook(tbl, FT_FN_BAD_LITE_SIZE, rest)
            }
        }
        var frame = begin
        var len = limit - begin
        if (limit >= LITE_BYTES) {
            while (len >= LITE_BYTES && frame <= limit - LITE_BYTES) {
                let element = ehHook(tbl, FT_FN_PUSH_ELEMENT, elements)
                let _ = ehDescribeLite(rawReadU64(frame), rawReadU64(frame + 8u64), rawReadU64(frame + 16u64), element)
                if (rawReadU64(element + STE_LINE) == LINE_HIDDEN) {
                    let _ = ehHook(tbl, FT_FN_POP_ELEMENT, elements)
                }
                frame = frame + LITE_BYTES
                len = len - LITE_BYTES
            }
        }
    }
    return 0u64
}

// Enters the managed raiser, which leaves the new exception pending. The raiser is a native-to-
// managed call, so its unwind stops there. The stack may not grow until it returns: a throw and
// catch inside it must not use up the inhibition of an enclosing native-to-managed call.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehCallRaiser(tbl: UInt64, kind: UInt64, message: UInt64): Unit {
    let raiser = ehHook(tbl, FT_FN_RAISER, 0u64)
    if (raiser == 0u64) {
        return
    }
    let _ = ehHook(tbl, FT_FN_SET_STACK_GROW, 0u64)
    let _ = ehHook2(tbl, FT_FN_CALL_RAISER, kind, message)
    let _ = ehHook(tbl, FT_FN_SET_STACK_GROW, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehRaise(tbl: UInt64, wrapper: UInt64, kind: UInt64): Unit {
    let _ = ehHook2(tbl, FT_FN_SET_MESSAGE, wrapper, 0u64)
    ehCallRaiser(tbl, kind, 0u64)
}

// `ExceptionManager::ThrowImplicitException`. The caller throws the pending exception.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehRaiseImplicit(kind: UInt8): UInt64 {
    let tbl = ehFrameTable()
    ehRaise(tbl, ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64), UInt64(kind))
    return 0u64
}

// `ExceptionManager::OutOfMemory`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehOutOfMemory(unused: UInt64): UInt64 {
    let _ = unused
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    if (rawReadU8(wrapper + EW_THROWING_OOM) == 0u8) {
        rawWriteU8(wrapper + EW_THROWING_OOM, 1u8)
        rawWriteU8(wrapper + EW_FATAL, 0u8)
        rawWriteU32(wrapper + EW_TYPE, EXCEPTION_OUT_OF_MEMORY)
        let _ = ehHook(tbl, FT_FN_OOM_DUMP, 0u64)
        ehRaise(tbl, wrapper, RAISE_OOM)
    } else {
        // Raising the first error ran out of memory too.
        let lite = wrapper + EW_LITE_FRAMES
        rawWriteU64(lite + 8u64, rawReadU64(lite))
        let _ = ehHook(tbl, FT_FN_RECORD_LITE, lite)
        ehRaise(tbl, wrapper, RAISE_OOM_RECURSION)
    }
    rawWriteU8(wrapper + EW_THROWING_OOM, 0u8)
    return 0u64
}

// `ExceptionManager::LocalRegionOutOfMemory`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehLocalRegionOutOfMemory(unused: UInt64): UInt64 {
    let _ = unused
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    rawWriteU8(wrapper + EW_FATAL, 0u8)
    rawWriteU32(wrapper + EW_TYPE, EXCEPTION_LOCAL_REGION_OUT_OF_MEMORY)
    ehRaise(tbl, wrapper, RAISE_LOCAL_REGION_OOM)
    return 0u64
}

// `ExceptionManager::StackOverflow`. It expands the stack guard; whatever ends the throw recovers
// it. A marker that is still set therefore means a second overflow before the first throw reached
// any of those, and continuing would recurse until the stack is gone.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehStackOverflow(size: UInt32, ip: UInt64): UInt64 {
    let tbl = ehFrameTable()
    if (tbl == 0u64) {
        return 0u64
    }
    let wrapper = ehHook(tbl, FT_FN_PENDING_WRAPPER, 0u64)
    if (wrapper == 0u64) {
        return 0u64
    }
    let first = rawReadU64(wrapper + EW_SOF_PC)
    if (first != 0u64) {
        let _ = ehHook2(tbl, FT_FN_SOF_REENTERED, first, ip)
    }
    let _ = ehHook(tbl, FT_FN_GUARD_EXPAND, 0u64)
    rawWriteU64(wrapper + EW_SOF_PC, ip)
    rawWriteU8(wrapper + EW_FATAL, 1u8)
    rawWriteU32(wrapper + EW_TYPE, EXCEPTION_STACK_OVERFLOW)
    rawWriteU32(wrapper + EW_ADJUSTED_SIZE, UInt32(ehHook(tbl, FT_FN_ADJUSTED_SIZE, UInt64(size)) & 0xFFFFFFFFu64))
    ehRaise(tbl, wrapper, RAISE_STACK_OVERFLOW)
    let _ = ehThrowPending(0u64)
    return 0u64
}

// `MCC_ThrowStackOverflowError`. Managed code gets here through a stub that adds a frame; the
// native-call failure path calls it directly.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehThrowStackOverflow(size: UInt32): UInt64 {
    let tbl = ehFrameTable()
    if (tbl == 0u64) {
        return ehThrowStackOverflowStandalone()
    }
    let fp = asmReadFp()
    var ip = rawReadU64(fp + FA_RETURN)
    if (ehIsC2R(tbl, ip)) {
        ip = rawReadU64(rawReadU64(fp + FA_CALLER) + FA_RETURN)
    }
    let _ = ehStackOverflow(size, ip)
    return 0u64
}

// `ExceptionManager::IncompatiblePackageExpection`. `message` is the address of a `CString`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehIncompatiblePackage(message: UInt64): UInt64 {
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    rawWriteU32(wrapper + EW_TYPE, EXCEPTION_INCOMPATIBLE_PACKAGE)
    let _ = ehHook2(tbl, FT_FN_SET_MESSAGE, wrapper, message)
    ehCallRaiser(tbl, RAISE_INCOMPATIBLE_PACKAGE, message)
    let _ = ehThrowPending(0u64)
    return 0u64
}

// `ExceptionManager::CheckAndThrowPendingException`. `message` is a C string.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehThrowRequired(message: UInt64): UInt64 {
    let tbl = ehFrameTable()
    if (rawReadU64(ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64) + EW_EXCEPTION_REF) == 0u64) {
        let _ = ehHook(tbl, FT_FN_NO_PENDING, message)
    }
    let _ = ehThrowPending(0u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDumpTrace(tbl: UInt64, wrapper: UInt64, trace: UInt64): Unit {
    let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_CLASS_NAME, rawReadU64(wrapper + EW_EXCEPTION_REF))
    let message = rawReadU64(wrapper + EW_MESSAGE)
    if (message != 0u64 && rawReadU64(wrapper + EW_MESSAGE_LENGTH) != 0u64) {
        let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_MESSAGE, message)
    }
    let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_NEWLINE, 0u64)
    let lite = wrapper + EW_LITE_FRAMES
    var folded = 0u64
    let liteBegin = rawReadU64(lite)
    let liteLimit = rawReadU64(lite + 8u64)
    if (liteBegin != 0u64 && liteBegin <= liteLimit) {
        let end = ehLiteEnd(lite)
        let rest = liteLimit - end
        if (rest == 8u64) {
            folded = rawReadU64(end)
            rawWriteU64(lite + 8u64, end)
        }
    }
    if (folded == SOF_TOP_FOLDED) {
        let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_FOLDED, 0u64)
    }
    if (trace != 0u64) {
        let begin = rawReadU64(trace)
        let last = rawReadU64(trace + 8u64)
        let end = ehTraceVectorEnd(trace)
        if (begin != 0u64 && begin <= last) {
            var element = begin
            var len = end - begin
            if (end >= STE_BYTES) {
                while (len >= STE_BYTES && element <= end - STE_BYTES) {
                    let _ = ehHook(tbl, FT_FN_DUMP_FRAME, element)
                    element = element + STE_BYTES
                    len = len - STE_BYTES
                }
            }
        }
    }
    if (folded == SOF_BOTTOM_FOLDED) {
        let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_FOLDED, 0u64)
    }
}

// `ExceptionManager::DumpException`: reports an uncaught exception, unless a handler is registered.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDumpException(unused: UInt64): UInt64 {
    let _ = unused
    let tbl = ehFrameTable()
    let wrapper = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
    let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_HEADER, 0u64)
    let trace = ehHook(tbl, FT_FN_TRACE_OPEN, 0u64)
    if (trace != 0u64) {
        let _ = ehDescribeLiteFrames(wrapper + EW_LITE_FRAMES, trace)
    }
    if (ehTraceVectorIsEmpty(trace)) {
        let _ = ehHook2(tbl, FT_FN_DUMP_LINE, DUMP_NO_TRACE, 0u64)
    }
    let hasHandler = ehHook(tbl, FT_FN_DUMP_LOCK, 1u64)
    if (ehShouldDispatchUncaught(hasHandler)) {
        let _ = ehHook2(tbl, FT_FN_DISPATCH_UNCAUGHT, wrapper, trace)
    } else {
        ehDumpTrace(tbl, wrapper, trace)
    }
    let _ = ehHook(tbl, FT_FN_DUMP_LOCK, 0u64)
    if (trace != 0u64) {
        let _ = ehHook(tbl, FT_FN_TRACE_CLOSE, trace)
    }
    return 0u64
}
