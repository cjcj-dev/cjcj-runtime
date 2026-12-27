// Layer 3c (`rt_eh`) — Standalone Zero-C++ Compiler-Call EH Entrypoints
//
// Completes the pure-Cangjie ABI surface for:
//   - `CJ_MCC_ThrowException` (`ehMccThrowException`)
//   - `CJ_MCC_PostThrowException` (`ehMccPostThrowException`)
//   - `CJ_MCC_GetExceptionWrapper` (`ehMccGetExceptionWrapper`)
//   - `CJ_MCC_GetExceptionTypeID` (`ehMccGetExceptionTypeId`)
//   - `CJ_MCC_EndCatch` (`ehEndCatch`)
//   - `__ccc_personality_v0` (`ehPersonalityV0`)
//   - `CJ_MCC_RegisterImplicitExceptionRaisers` (`ehMccRegisterImplicitExceptionRaisers`)
//   - `CJ_MCC_FillInStackTrace` (`ehMccFillInStackTraceRaw`)
//   - `CJ_MCC_DecodeStackTrace` (`ehMccDecodeStackTraceRaw`)
//
// Works BOTH when a C++ `EhFrameTable` is bound AND completely standalone with
// ZERO C++ files (pure-Cangjie `ehGetThreadWrapper` + `unwindCapturePcs` +
// `rt_loader` + `ehDemangle`). Every function is `@OverflowWrapping @NoHeapAlloc
// @NoStackGrow @NoWriteBarrierRec` and returns `UInt64` for C `void` symbols.

package rt_eh

import rt_asm.{asmReadFp, asmCallFn3}
import rt_loader.{loaderFindFuncStart, loaderFindFuncDesc, funcDescStackMap}
import rt_mem.{
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    rawReadU8,
    rawWriteU8,
    rawReadU64,
    rawWriteU64,
    rawMemCopy,
    rawMemZero
}

// Off-heap global slot for `CJ_MCC_RegisterImplicitExceptionRaisers` (`CompilerCalls.cpp:786`).
public var g_ehImplicitExceptionRaiser: UInt64 = 0u64

// Off-heap exception message snapshot buffer (per-process bounded scratch for standalone traces).
const EH_MSG_CAP: UInt64 = 256u64

// Decoded stack trace output struct (`ehMccDecodeStackTraceRaw`).
@C
public struct EhDecodedFrame {
    public var lineNumber: UInt64 = 0u64
    public var classLen: UInt64 = 0u64
    public var methodLen: UInt64 = 0u64
    public var fileLen: UInt64 = 0u64
}

// `CJ_MCC_RegisterImplicitExceptionRaisers` (`CompilerCalls.cpp:786-790`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccRegisterImplicitExceptionRaisers(raiser: UInt64): UInt64 {
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_ehImplicitExceptionRaiser) }, raiser)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehGetImplicitExceptionRaiser(): UInt64 {
    return atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ehImplicitExceptionRaiser) })
}

// Invokes the registered implicit exception raiser (`void (*)(uint8_t kind)`) if present.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehInvokeImplicitExceptionRaiser(kind: UInt8): UInt64 {
    let fnPtr = ehGetImplicitExceptionRaiser()
    if (fnPtr == 0u64) {
        return 0u64
    }
    return asmCallFn3(fnPtr, UInt64(kind), 0u64, 0u64)
}

// `CJ_MCC_GetExceptionWrapper` (`CompilerCalls.cpp:792`)
// Uses the C++ `EhFrameTable` hook when bound; otherwise serves the pure-Cangjie
// per-thread off-heap `ExceptionWrapper` slot directly.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccGetExceptionWrapper(): UInt64 {
    let tbl = ehFrameTable()
    if (tbl != 0u64) {
        let w = ehHook(tbl, FT_FN_EXCEPTION_WRAPPER, 0u64)
        if (w != 0u64) {
            return w
        }
    }
    return ehGetThreadWrapper()
}

// `CJ_MCC_GetExceptionTypeID` (`CompilerCalls.cpp:794`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccGetExceptionTypeId(): UInt32 {
    let wrapper = ehMccGetExceptionWrapper()
    if (wrapper == 0u64) {
        return 0u32
    }
    if (ehFrameTable() != 0u64) {
        return UInt32(rawReadU64(wrapper + EW_TYPE_INDEX) & 0xFFFF_FFFFu64)
    }
    return UInt32(rawReadU64(wrapper + EH_SLOT_OFF_TYPE_INDEX) & 0xFFFF_FFFFu64)
}

// `CJ_MCC_ThrowException` (`CompilerCalls.cpp:783`):
// Standalone-capable: routes to `ehThrowObject` if `EhFrameTable` is bound,
// otherwise performs pure-Cangjie `ehRecordThrow` (recording exRef, capturing
// managed stack trace, and scanning LSDA landing pads).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccThrowException(exRef: UInt64): UInt64 {
    if (ehFrameTable() != 0u64) {
        return ehThrowObject(exRef)
    }
    return ehRecordThrow(exRef)
}

// `CJ_MCC_PostThrowException` (`CompilerCalls.cpp:777-781` / `ExceptionManager::BeginCatch`):
// Extracts the thrown exception reference from `wrapperPtr` (or current thread wrapper
// if null), clears the active pending exception state, and returns the caught reference.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccPostThrowException(wrapperPtr: UInt64): UInt64 {
    if (ehFrameTable() != 0u64) {
        return ehBeginCatch(wrapperPtr)
    }
    let wrapper = if (wrapperPtr != 0u64) { wrapperPtr } else { ehGetThreadWrapper() }
    if (wrapper == 0u64) {
        return 0u64
    }
    let exRef = rawReadU64(wrapper + EH_SLOT_OFF_EX_REF)
    ehClearWrapper(wrapper)
    return exRef
}

// `CJ_MCC_FillInStackTrace` core (`CompilerCalls.cpp:855-945`):
// Captures up to `maxFrames` live managed frame triples `(ip, funcStart, funcDesc)`
// into `outTriplesAddr` (each triple = 3 * UInt64 = 24 bytes) and mirrors the PCs
// into the current thread's `ExceptionWrapper`. Returns the number of triples written.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccFillInStackTraceRaw(outTriplesAddr: UInt64, maxFrames: Int64): Int64 {
    if (outTriplesAddr == 0u64 || maxFrames <= 0) {
        return 0
    }
    let cap = if (maxFrames > EH_MAX_TRACE_FRAMES) { EH_MAX_TRACE_FRAMES } else { maxFrames }
    var pcsBuf: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64)
    let pcsAddr = UInt64(unsafe { CPointer<UInt8>(inout pcsBuf).toUIntNative() })
    let fp = asmReadFp()
    let n = unwindCapturePcs(fp, pcsAddr, cap, true)

    let wrapper = ehGetThreadWrapper()
    if (wrapper != 0u64) {
        rawWriteU64(wrapper + EH_SLOT_OFF_TRACE_COUNT, UInt64(n))
        if (n > 0) {
            rawWriteU64(wrapper + EH_SLOT_OFF_TOP_MANAGED_PC, rawReadU64(pcsAddr))
            rawMemCopy(wrapper + EH_SLOT_OFF_TRACE_PCS, pcsAddr, UInt64(n) * 8u64)
        }
    }

    var i: Int64 = 0
    while (i < n) {
        let ip = rawReadU64(pcsAddr + UInt64(i) * 8u64)
        let funcStart = loaderFindFuncStart(ip)
        let funcDesc = loaderFindFuncDesc(ip)
        let dst = outTriplesAddr + UInt64(i) * 24u64
        rawWriteU64(dst, ip)
        rawWriteU64(dst + 8u64, funcStart)
        rawWriteU64(dst + 16u64, funcDesc)
        i = i + 1
    }
    return n
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehCopyCStr(dst: UInt64, dstCap: Int64, src: UInt64, srcLen: UInt64): UInt64 {
    if (dst == 0u64 || dstCap <= 0) {
        return 0u64
    }
    let maxCopy = UInt64(dstCap - 1)
    let n = if (srcLen < maxCopy) { srcLen } else { maxCopy }
    if (n > 0u64 && src != 0u64) {
        rawMemCopy(dst, src, n)
    }
    rawWriteU8(dst + n, 0u8)
    return n
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehFindCStrLen(addr: UInt64, cap: UInt64): UInt64 {
    if (addr == 0u64) { return 0u64 }
    var n: UInt64 = 0u64
    while (n < cap) {
        if (rawReadU8(addr + n) == 0u8) { break }
        n = n + 1u64
    }
    return n
}

// Splits a demangled `pkg.Class.method(...)` or `pkg.func(...)` name into
// `(classLen, methodOffset, methodLen)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehSplitClassAndMethod(
    src: UInt64,
    srcLen: UInt64,
    classDst: UInt64,
    classCap: Int64,
    methodDst: UInt64,
    methodCap: Int64
): (UInt64, UInt64) {
    // Stop searching for '.' before the first '(' of parameter list.
    var parenPos = srcLen
    var i: UInt64 = 0u64
    while (i < srcLen) {
        if (rawReadU8(src + i) == 40u8) { // '('
            parenPos = i
            break
        }
        i = i + 1u64
    }
    var lastDot: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64
    i = 0u64
    while (i < parenPos) {
        if (rawReadU8(src + i) == 46u8) { // '.'
            lastDot = i
        }
        i = i + 1u64
    }
    if (lastDot == 0xFFFF_FFFF_FFFF_FFFFu64) {
        let cLen = ehCopyCStr(classDst, classCap, 0u64, 0u64)
        let mLen = ehCopyCStr(methodDst, methodCap, src, srcLen)
        return (cLen, mLen)
    }
    let cLen = ehCopyCStr(classDst, classCap, src, lastDot)
    let mStart = lastDot + 1u64
    let mLen = ehCopyCStr(methodDst, methodCap, src + mStart, srcLen - mStart)
    return (cLen, mLen)
}

// `CJ_MCC_DecodeStackTrace` core (`CompilerCalls.cpp:959-1030`):
// Decodes `(ip, startPc, funcDesc)` into demangled class name, method name,
// source file name, and line number using `rt_eh`'s pure-Cangjie `unwindDecodePc`
// + `ehDemangle`. Returns `true` if the frame resolved via registered metadata.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehMccDecodeStackTraceRaw(
    ip: UInt64,
    startPc: UInt64,
    funcDesc: UInt64,
    outClassBuf: UInt64,
    classCap: Int64,
    outMethodBuf: UInt64,
    methodCap: Int64,
    outFileBuf: UInt64,
    fileCap: Int64,
    outMeta: UInt64
): Bool {
    let _ = startPc
    let _ = funcDesc
    if (outMeta != 0u64) {
        rawMemZero(outMeta, 32u64)
    }
    var rawName: VArray<UInt8, $256> = VArray<UInt8, $256>(repeat: 0u8)
    var rawFile: VArray<UInt8, $256> = VArray<UInt8, $256>(repeat: 0u8)
    let rawNamePtr = unsafe { CPointer<UInt8>(inout rawName) }
    let rawFilePtr = unsafe { CPointer<UInt8>(inout rawFile) }
    let resolvedDesc = unwindDecodePc(ip, rawNamePtr, 256, rawFilePtr, 256)
    if (resolvedDesc == 0u64) {
        let _ = ehCopyCStr(outClassBuf, classCap, 0u64, 0u64)
        let _ = ehCopyCStr(outMethodBuf, methodCap, 0u64, 0u64)
        let _ = ehCopyCStr(outFileBuf, fileCap, 0u64, 0u64)
        return false
    }
    let nameAddr = UInt64(rawNamePtr.toUIntNative())
    let fileAddr = UInt64(rawFilePtr.toUIntNative())
    let nameLen = ehFindCStrLen(nameAddr, 255u64)
    let fileLen = ehFindCStrLen(fileAddr, 255u64)

    var lineNum: UInt64 = 0u64
    let smAddr = funcDescStackMap(resolvedDesc)
    if (smAddr != 0u64) {
        let fStart = if (startPc != 0u64) { startPc } else { loaderFindFuncStart(ip) }
        if (fStart != 0u64 && ip >= fStart) {
            let smPtr = unsafe { CPointer<UInt8>() + Int64(smAddr) }
            lineNum = UInt64(unsafe { ehDecodeLineNumber(smPtr, UIntNative(fStart), UIntNative(ip), true) })
        }
    }

    // Attempt pure-Cangjie demangling if symbol looks mangled (`_CN` or `_CG`).
    var demBuf: VArray<UInt8, $512> = VArray<UInt8, $512>(repeat: 0u8)
    let demAddr = UInt64(unsafe { CPointer<UInt8>(inout demBuf).toUIntNative() })
    var chosenAddr = nameAddr
    var chosenLen = nameLen
    if (nameLen >= 3u64 && rawReadU8(nameAddr) == 95u8 && rawReadU8(nameAddr + 1u64) == 67u8) {
        let outLen = ehDemangle(nameAddr, nameLen, 0u64, demAddr, 512u64, 0u64)
        if (outLen > 0u64 && outLen < 512u64) {
            chosenAddr = demAddr
            chosenLen = outLen
        }
    }

    let (cLen, mLen) = ehSplitClassAndMethod(
        chosenAddr, chosenLen, outClassBuf, classCap, outMethodBuf, methodCap
    )
    let fLen = ehCopyCStr(outFileBuf, fileCap, fileAddr, fileLen)
    if (outMeta != 0u64) {
        rawWriteU64(outMeta, lineNum)
        rawWriteU64(outMeta + 8u64, cLen)
        rawWriteU64(outMeta + 16u64, mLen)
        rawWriteU64(outMeta + 24u64, fLen)
    }
    return true
}
