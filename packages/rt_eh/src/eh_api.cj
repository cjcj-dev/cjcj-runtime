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

import rt_sys.{sysCarrierTls, TLD_OFFSET_EH_WRAPPER, vmemCommitAnon, vmemRelease}
import rt_obj.{rtStackMapDecodeFrameSize, rtStackMapDecodePrologue, stateWordBitsTypeInfoAddr, aarch64ManagedCallerSP, aarch64CalleeSavedByteOffset}
import rt_asm.{asmReadFp, asmReadSp, asmCallFn3, asmCallFn3WithTls}
import rt_loader.{loaderFindFunc, loaderFindFuncStart, loaderFindFuncDesc, funcDescStackMap}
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
const EH_TLD_PROTECT_ADDR: UInt64 = 40u64
const EH_TLD_SAVED_GUARD: UInt64 = 464u64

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

// Re-arms TLD+40 stack guard from TLD+464 once SP has unwound safely above savedGuard.
// Never re-arms while EH_SLOT_OFF_INIT_RETURN is active (StackOverflowError construction).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehReArmStackGuard(tls: UInt64): Unit {
    if (tls != 0u64 && rawReadU64(tls + EH_TLD_PROTECT_ADDR) == 0u64) {
        let wrapper = rawReadU64(tls + TLD_OFFSET_EH_WRAPPER)
        if (wrapper != 0u64 && rawReadU64(wrapper + EH_SLOT_OFF_INIT_RETURN) != 0u64) {
            return
        }
        let savedGuard = rawReadU64(tls + EH_TLD_SAVED_GUARD)
        if (savedGuard != 0u64 && asmReadSp() > savedGuard) {
            rawWriteU64(tls + EH_TLD_PROTECT_ADDR, savedGuard)
        }
    }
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
    ehReArmStackGuard(sysCarrierTls())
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
        let (funcStart, funcDesc) = loaderFindFunc(ip)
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
    var lastSep: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64
    var sepLen: UInt64 = 0u64
    i = 0u64
    while (i < parenPos) {
        let c = rawReadU8(src + i)
        if (c == 46u8) { // '.'
            lastSep = i
            sepLen = 1u64
        } else if (c == 58u8 && i + 1u64 < parenPos && rawReadU8(src + i + 1u64) == 58u8) { // "::"
            lastSep = i
            sepLen = 2u64
            i = i + 1u64
        }
        i = i + 1u64
    }
    if (lastSep == 0xFFFF_FFFF_FFFF_FFFFu64) {
        let cLen = ehCopyCStr(classDst, classCap, 0u64, 0u64)
        let mLen = ehCopyCStr(methodDst, methodCap, src, srcLen)
        return (cLen, mLen)
    }
    let cLen = ehCopyCStr(classDst, classCap, src, lastSep)
    let mStart = lastSep + sepLen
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
    var rawName: VArray<UInt8, $1024> = VArray<UInt8, $1024>(repeat: 0u8)
    var rawFile: VArray<UInt8, $256> = VArray<UInt8, $256>(repeat: 0u8)
    let rawNamePtr = unsafe { CPointer<UInt8>(inout rawName) }
    let rawFilePtr = unsafe { CPointer<UInt8>(inout rawFile) }
    let resolvedDesc = unwindDecodePc(ip, rawNamePtr, 1024, rawFilePtr, 256)
    if (resolvedDesc == 0u64) {
        let _ = ehCopyCStr(outClassBuf, classCap, 0u64, 0u64)
        let _ = ehCopyCStr(outMethodBuf, methodCap, 0u64, 0u64)
        let _ = ehCopyCStr(outFileBuf, fileCap, 0u64, 0u64)
        return false
    }
    let nameAddr = UInt64(rawNamePtr.toUIntNative())
    let fileAddr = UInt64(rawFilePtr.toUIntNative())
    let nameLen = ehFindCStrLen(nameAddr, 1023u64)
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

    // Attempt pure-Cangjie demangling if symbol looks mangled (`_CN`, `_CG`, `_CP`, `_CV`).
    var demBuf: VArray<UInt8, $4096> = VArray<UInt8, $4096>(repeat: 0u8)
    let demAddr = UInt64(unsafe { CPointer<UInt8>(inout demBuf).toUIntNative() })
    var demOut: VArray<UInt64, $4> = VArray<UInt64, $4>(repeat: 0u64)
    let outAddr = UInt64(unsafe { CPointer<UInt64>(inout demOut).toUIntNative() })
    var dynDem = 0u64
    let dynDemBytes = 16384u64
    var chosenAddr = nameAddr
    var chosenLen = nameLen
    if (nameLen >= 3u64 && rawReadU8(nameAddr) == 95u8 && rawReadU8(nameAddr + 1u64) == 67u8) {
        var status = ehDemangle(nameAddr, nameLen, 0u64, demAddr, 4096u64, outAddr)
        if (status == 0u64) {
            dynDem = vmemCommitAnon(dynDemBytes)
            if (dynDem != 0u64) {
                status = ehDemangle(nameAddr, nameLen, 0u64, dynDem, dynDemBytes, outAddr)
            }
        }
        if (status == 1u64 && demOut[0] != 0u64 && demOut[1] > 0u64) {
            chosenAddr = demOut[0]
            chosenLen = demOut[1]
        }
    }

    let (cLen, mLen) = ehSplitClassAndMethod(
        chosenAddr, chosenLen, outClassBuf, classCap, outMethodBuf, methodCap
    )
    if (dynDem != 0u64) {
        let _ = vmemRelease(dynDem, dynDemBytes)
    }
    let fLen = ehCopyCStr(outFileBuf, fileCap, fileAddr, fileLen)
    if (outMeta != 0u64) {
        rawWriteU64(outMeta, lineNum)
        rawWriteU64(outMeta + 8u64, cLen)
        rawWriteU64(outMeta + 16u64, mLen)
        rawWriteU64(outMeta + 24u64, fLen)
    }
    return true
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtEhDecodeStackTraceRaw(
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
): UInt32 {
    return if (ehMccDecodeStackTraceRaw(
        ip, startPc, funcDesc,
        outClassBuf, classCap,
        outMethodBuf, methodCap,
        outFileBuf, fileCap,
        outMeta
    )) { 1u32 } else { 0u32 }
}

@When[arch == "aarch64"]
const EH_REG_COUNT: UInt32 = 20u32
@When[arch != "aarch64" && os == "Windows"]
const EH_REG_COUNT: UInt32 = 17u32
@When[arch != "aarch64" && os != "Windows"]
const EH_REG_COUNT: UInt32 = 5u32

@When[arch == "aarch64"]
const EH_CTX_BYTES: UInt64 = 184u64
@When[arch != "aarch64" && os == "Windows"]
const EH_CTX_BYTES: UInt64 = 240u64
@When[arch != "aarch64" && os != "Windows"]
const EH_CTX_BYTES: UInt64 = 64u64

@When[arch == "aarch64" && os != "macOS" && os != "iOS"]
const EH_SLOT_FACTOR: Int64 = 8i64
@When[arch != "aarch64" || os == "macOS" || os == "iOS"]
const EH_SLOT_FACTOR: Int64 = -8i64

// Direct landing-pad transfer boundary: an escaping exception from an
// initializer or implicit-exception raiser stops at cj_call_fn3_with_tls.
@FastNative
foreign func cj_tls_call_return_pc(): UInt64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehInitReturnPc(): UInt64 { return unsafe { cj_tls_call_return_pc() } }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehCallInitializer(fn: UInt64, tls: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64 || rawReadU64(wrapper + EH_SLOT_OFF_EX_REF) != 0u64) { return 1u64 }
    let previous = rawReadU64(wrapper + EH_SLOT_OFF_INIT_RETURN)
    rawWriteU64(wrapper + EH_SLOT_OFF_INIT_RETURN, ehInitReturnPc())
    // Unit has no defined return register. Only an escaping exception is failure.
    let _ = asmCallFn3WithTls(fn, 0u64, 0u64, 0u64, tls)
    rawWriteU64(wrapper + EH_SLOT_OFF_INIT_RETURN, previous)
    let guardTls = if (tls != 0u64) { tls } else { sysCarrierTls() }
    if (rawReadU64(wrapper + EH_SLOT_OFF_EX_REF) != 0u64) {
        ehClearWrapper(wrapper)
        ehReArmStackGuard(guardTls)
        return 1u64
    }
    ehReArmStackGuard(guardTls)
    return 0u64
}

// Cleanup transfer boundary for reflective `ApplyCangjieMethodStub` calls:
// an escaping exception stops at `ApplyCangjieMethodStub` (whose saved FP is
// `callerFp`) so `rtApply` can release native buffers/pins/root ranges before
// rethrowing across the C2R stub to the managed caller.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehEnterApplyBoundary(callerFp: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64) { return 0u64 }
    let prev = rawReadU64(wrapper + EH_SLOT_OFF_APPLY_FP)
    rawWriteU64(wrapper + EH_SLOT_OFF_APPLY_FP, callerFp)
    return prev
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehLeaveApplyBoundary(prev: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64) { return 0u64 }
    rawWriteU64(wrapper + EH_SLOT_OFF_APPLY_FP, prev)
    let ex = rawReadU64(wrapper + EH_SLOT_OFF_EX_REF)
    if (ex != 0u64) {
        ehClearWrapper(wrapper)
    }
    return ex
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehArmRethrowC2R(): Unit {
    let wrapper = ehGetThreadWrapper()
    if (wrapper != 0u64) {
        rawWriteU64(wrapper + EH_SLOT_OFF_RETHROW_C2R, 1u64)
    }
}

const EH_MAX_TRANSFER_STEPS: UInt64 = 524288u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehRaiseStackOverflowObject(tls: UInt64): UInt64 {
    return ehImplicitObject(tls, 1u64)
}

// Standalone MCC_ThrowStackOverflowError path when no C++ EhFrameTable is bound:
// disarm TLD+40 so StackOverflowError construction runs safely in the margin,
// build the error object, clear the wrapper (non-prologue call site), and return
// the object for the stub to unwind via CJ_MCC_ThrowException.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehThrowStackOverflowStandalone(): UInt64 {
    let tls = sysCarrierTls()
    if (tls == 0u64) { return 0u64 }
    let curGuard = rawReadU64(tls + EH_TLD_PROTECT_ADDR)
    if (curGuard != 0u64) { rawWriteU64(tls + EH_TLD_SAVED_GUARD, curGuard) }
    rawWriteU64(tls + EH_TLD_PROTECT_ADDR, 0u64)
    let ex = ehRaiseStackOverflowObject(tls)
    if (ex == 0u64) {
        if (curGuard != 0u64) { rawWriteU64(tls + EH_TLD_PROTECT_ADDR, curGuard) }
        return 0u64
    }
    let wrapper = ehGetThreadWrapper()
    if (wrapper != 0u64) { ehClearWrapper(wrapper) }
    return ex
}

// The std.core raiser's kind 2 uses the preallocated global error. Run it
// within the initializer boundary, then throw at the managed allocation PC.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehAllocationFailure(): UInt64 {
    let ex = ehImplicitObject(sysCarrierTls(), 2u64)
    if (ex != 0u64) { ehClearWrapper(ehGetThreadWrapper()) }
    return ex
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehImplicitObject(tls: UInt64, kind: UInt64): UInt64 {
    let raiser = ehGetImplicitExceptionRaiser()
    let wrapper = ehGetThreadWrapper()
    let boundary = ehInitReturnPc()
    if (raiser == 0u64 || wrapper == 0u64 || boundary == 0u64) { return 0u64 }
    let prevInit = rawReadU64(wrapper + EH_SLOT_OFF_INIT_RETURN)
    let prevEx = rawReadU64(wrapper + EH_SLOT_OFF_EX_REF)
    rawWriteU64(wrapper + EH_SLOT_OFF_EX_REF, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_INIT_RETURN, boundary)
    let _ = asmCallFn3WithTls(raiser, kind, 0u64, 0u64, tls)
    rawWriteU64(wrapper + EH_SLOT_OFF_INIT_RETURN, prevInit)
    let ex = rawReadU64(wrapper + EH_SLOT_OFF_EX_REF)
    if (ex == 0u64) {
        rawWriteU64(wrapper + EH_SLOT_OFF_EX_REF, prevEx)
    }
    return ex
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehTakeStackOverflowObject(): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64) { return 0u64 }
    let ex = rawReadU64(wrapper + EH_SLOT_OFF_EX_REF)
    ehClearWrapper(wrapper)
    rawWriteU64(wrapper + EH_SLOT_OFF_SOF_PENDING, 1u64)
    return ex
}

@When[arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindPrologueFrame(fp: UInt64, map: UInt64, context: UInt64): Bool {
    var ids = VArray<UInt32, $20>(repeat: 0u32)
    var offsets = VArray<UInt32, $20>(repeat: 0u32)
    var above = 0u32
    unsafe {
        let idPtr = CPointer<UInt32>(inout ids)
        let offPtr = CPointer<UInt32>(inout offsets)
        let count = rtStackMapDecodePrologue(CPointer<UInt8>() + Int64(map), idPtr, offPtr, EH_REG_COUNT)
        var i = 0i64
        while (i < Int64(count)) {
            let reg = idPtr.read(i)
            let off = offPtr.read(i)
            if (reg >= EH_REG_COUNT) { return false }
            if (EH_SLOT_FACTOR > 0 && off > 1u32) { above += 1u32 }
            let slot = fp + UInt64(aarch64CalleeSavedByteOffset(reg, off, EH_SLOT_FACTOR))
            rawWriteU64(context + 24u64 + UInt64(reg) * 8u64, rawReadU64(slot))
            i += 1
        }
    }
    let sp = aarch64ManagedCallerSP(UIntNative(fp), above, EH_SLOT_FACTOR < 0)
    rawWriteU64(context + 8u64, UInt64(sp))
    return true
}

@When[arch != "aarch64" && os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindPrologueFrame(fp: UInt64, map: UInt64, context: UInt64): Bool {
    var ids = VArray<UInt32, $20>(repeat: 0u32)
    var offsets = VArray<UInt32, $20>(repeat: 0u32)
    unsafe {
        let idPtr = CPointer<UInt32>(inout ids)
        let offPtr = CPointer<UInt32>(inout offsets)
        let count = rtStackMapDecodePrologue(CPointer<UInt8>() + Int64(map), idPtr, offPtr, EH_REG_COUNT)
        var i = 0i64
        while (i < Int64(count)) {
            let reg = idPtr.read(i)
            let off = offPtr.read(i)
            if (reg >= EH_REG_COUNT) { return false }
            let slot = fp - UInt64(off) * 8u64
            if (reg < 7u32) {
                rawWriteU64(context + 24u64 + UInt64(reg) * 8u64, rawReadU64(slot))
            } else {
                let dst = context + 80u64 + UInt64(reg - 7u32) * 16u64
                rawWriteU64(dst, rawReadU64(slot))
                rawWriteU64(dst + 8u64, rawReadU64(slot + 8u64))
            }
            i += 1
        }
    }
    rawWriteU64(context + 8u64, fp + 16u64)
    return true
}

@When[arch != "aarch64" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindPrologueFrame(fp: UInt64, map: UInt64, context: UInt64): Bool {
    var ids = VArray<UInt32, $20>(repeat: 0u32)
    var offsets = VArray<UInt32, $20>(repeat: 0u32)
    unsafe {
        let idPtr = CPointer<UInt32>(inout ids)
        let offPtr = CPointer<UInt32>(inout offsets)
        let count = rtStackMapDecodePrologue(CPointer<UInt8>() + Int64(map), idPtr, offPtr, EH_REG_COUNT)
        var i = 0i64
        while (i < Int64(count)) {
            let reg = idPtr.read(i)
            let off = offPtr.read(i)
            if (reg >= EH_REG_COUNT) { return false }
            let slot = fp - UInt64(off) * 8u64
            rawWriteU64(context + 24u64 + UInt64(reg) * 8u64, rawReadU64(slot))
            i += 1
        }
    }
    rawWriteU64(context + 8u64, fp + 16u64)
    return true
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehFrameAnchor(fp: UInt64, map: UInt64): UInt64 {
    return fp + UInt64(unsafe { rtStackMapDecodeFrameSize(CPointer<UInt8>() + Int64(map)) })
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehFrameAnchor(fp: UInt64, _: UInt64): UInt64 {
    return fp
}

@When[arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindC2RStubFrame(stubFp: UInt64, context: UInt64): Unit {
    rawWriteU64(context + 8u64, stubFp + 112u64)
    rawWriteU64(context + 16u64, rawReadU64(stubFp))
    var r = 0u64
    while (r < 9u64) {
        rawWriteU64(context + 24u64 + r * 8u64, rawReadU64(stubFp + 32u64 + r * 8u64))
        r += 1u64
    }
    let tls = sysCarrierTls()
    rawWriteU64(context + 96u64, if (tls != 0u64) { tls } else { rawReadU64(stubFp + 104u64) })
}

@When[arch != "aarch64" && os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindC2RStubFrame(stubFp: UInt64, context: UInt64): Unit {
    rawWriteU64(context + 8u64, stubFp + 16u64)
    rawWriteU64(context + 16u64, rawReadU64(stubFp))
    rawWriteU64(context + 24u64, rawReadU64(stubFp - 56u64))
    rawWriteU64(context + 32u64, rawReadU64(stubFp - 48u64))
    rawWriteU64(context + 40u64, rawReadU64(stubFp - 40u64))
    rawWriteU64(context + 48u64, rawReadU64(stubFp - 32u64))
    rawWriteU64(context + 56u64, rawReadU64(stubFp - 24u64))
    rawWriteU64(context + 64u64, rawReadU64(stubFp - 16u64))
    let tls = sysCarrierTls()
    rawWriteU64(context + 72u64, if (tls != 0u64) { tls } else { rawReadU64(stubFp - 8u64) })
}

@When[arch != "aarch64" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ehUnwindC2RStubFrame(stubFp: UInt64, context: UInt64): Unit {
    rawWriteU64(context + 8u64, stubFp + 16u64)
    rawWriteU64(context + 16u64, rawReadU64(stubFp))
    rawWriteU64(context + 24u64, rawReadU64(stubFp - 40u64))
    rawWriteU64(context + 32u64, rawReadU64(stubFp - 32u64))
    rawWriteU64(context + 40u64, rawReadU64(stubFp - 24u64))
    rawWriteU64(context + 48u64, rawReadU64(stubFp - 16u64))
    let tls = sysCarrierTls()
    rawWriteU64(context + 56u64, if (tls != 0u64) { tls } else { rawReadU64(stubFp - 8u64) })
}

// The throw entry captures the caller's PC, SP, FP, then the callee-saves
// in StackMap register order. Walk only managed frames. The saved SP for a
// landing pad is the caller SP at its call site, before any runtime frames.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehFindTransfer(ex: UInt64, context: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64 || ex == 0u64) { return 0u64 }
    let skipPrologue0 = rawReadU64(wrapper + EH_SLOT_OFF_SOF_PENDING) != 0u64
    rawWriteU64(wrapper + EH_SLOT_OFF_SOF_PENDING, 0u64)
    let rethrowC2R = rawReadU64(wrapper + EH_SLOT_OFF_RETHROW_C2R) != 0u64
    rawWriteU64(wrapper + EH_SLOT_OFF_RETHROW_C2R, 0u64)
    let thrownTi = stateWordBitsTypeInfoAddr(rawReadU64(ex))
    rawWriteU64(wrapper + EH_SLOT_OFF_EX_REF, ex)
    rawWriteU64(wrapper + EH_SLOT_OFF_THROW_COUNT, rawReadU64(wrapper + EH_SLOT_OFF_THROW_COUNT) + 1u64)
    var pc = rawReadU64(context)
    var fp = rawReadU64(context + 16u64)
    if (rethrowC2R) {
        var walkFp = fp
        var steps = 0u64
        var foundManaged = false
        while (walkFp != 0u64 && (walkFp & 7u64) == 0u64 && steps < 16u64) {
            let retPc = rawReadU64(walkFp + 8u64)
            let nextFp = rawReadU64(walkFp)
            if (retPc != 0u64 && loaderFindFuncDesc(retPc - 1u64) != 0u64) {
                ehUnwindC2RStubFrame(walkFp, context)
                pc = retPc
                fp = nextFp
                foundManaged = true
                break
            }
            if (nextFp <= walkFp || nextFp - walkFp > UNWIND_MAX_FRAME_STRIDE || (nextFp & 7u64) != 0u64) {
                break
            }
            walkFp = nextFp
            steps += 1u64
        }
        if (!foundManaged) { return 0u64 }
    }
    rawWriteU64(wrapper + EH_SLOT_OFF_TOP_MANAGED_PC, pc - 1u64)
    var n = 0u64
    while (pc != 0u64 && fp != 0u64 && n < EH_MAX_TRANSFER_STEPS) {
        if (pc == rawReadU64(wrapper + EH_SLOT_OFF_INIT_RETURN)) {
            rawWriteU64(context + 16u64, fp)
            return pc
        }
        let applyCallerFp = rawReadU64(wrapper + EH_SLOT_OFF_APPLY_FP)
        if (applyCallerFp != 0u64 && rawReadU64(fp) == applyCallerFp &&
            loaderFindFuncDesc(pc - 1u64) == 0u64) {
            rawWriteU64(context + 16u64, fp)
            return pc
        }
        let desc = loaderFindFuncDesc(pc - 1u64)
        if (desc == 0u64) { return 0u64 }
        if (n < UInt64(EH_MAX_TRACE_FRAMES)) {
            rawWriteU64(wrapper + EH_SLOT_OFF_TRACE_PCS + n * 8u64, pc - 1u64)
            rawWriteU64(wrapper + EH_SLOT_OFF_TRACE_COUNT, n + 1u64)
        }
        let res = ehLookupLandingPad(pc - 1u64, thrownTi)
        if (res.hasLandingPad) {
            rawWriteU64(wrapper + EH_SLOT_OFF_LANDING_PAD, UInt64(res.landingPad))
            rawWriteU64(wrapper + EH_SLOT_OFF_TYPE_INDEX, res.typeIndex)
            rawWriteU64(wrapper + EH_SLOT_OFF_IS_CAUGHT, if (res.isCaught) { 1u64 } else { 0u64 })
            rawWriteU64(context + 16u64, fp)
            rawMemCopy(wrapper + EH_SAVED_CONTEXT, context, EH_CTX_BYTES)
            let tls = sysCarrierTls()
            if (tls != 0u64 && rawReadU64(tls + EH_TLD_PROTECT_ADDR) == 0u64) {
                let savedGuard = rawReadU64(tls + EH_TLD_SAVED_GUARD)
                if (savedGuard != 0u64 && rawReadU64(context + 8u64) > savedGuard) {
                    rawWriteU64(tls + EH_TLD_PROTECT_ADDR, savedGuard)
                }
            }
            return UInt64(res.landingPad)
        }
        let map = funcDescStackMap(desc)
        if (map == 0u64) { return 0u64 }
        let fa = ehFrameAnchor(fp, map)
        if (n == 0u64 && skipPrologue0) {
            // StackOverflowError fired in prologue before callee-saved registers
            // were spilled; live registers in `context` already belong to caller.
            rawWriteU64(context + 8u64, fa + 16u64)
        } else {
            if (!ehUnwindPrologueFrame(fa, map, context)) { return 0u64 }
        }
        let next = rawReadU64(fa)
        if (next <= fa || next - fa > UNWIND_MAX_FRAME_STRIDE || (next & 7u64) != 0u64) {
            return 0u64
        }
        pc = rawReadU64(fa + 8u64)
        fp = next
        n += 1u64
    }
    return 0u64
}

// The address to resume `ex` at. The transfer stubs trap on 0, so an exception that no frame
// can take, such as one escaping a callback on a native thread, is reported here.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehPrepareTransfer(ex: UInt64, context: UInt64): UInt64 {
    let target = ehFindTransfer(ex, context)
    if (target == 0u64) { ehAbortUncaught(ex) }
    return target
}

// RestoreContextForEH uses a register block followed by FP and SP on x64.
// AArch64 includes FP and LR in the block and places SP after d15.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRestoreContext(dst: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64) { return 0u64 }
    let src = wrapper + EH_SAVED_CONTEXT
    if (EH_REG_COUNT == 5u32) {
        rawMemCopy(dst, src + 24u64, 40u64)
        rawWriteU64(dst + 40u64, rawReadU64(src + 16u64))
        rawWriteU64(dst + 48u64, rawReadU64(src + 8u64))
    } else if (EH_REG_COUNT == 17u32) {
        rawMemCopy(dst, src + 24u64, 56u64)
        rawWriteU64(dst + 56u64, 0u64)
        rawMemCopy(dst + 64u64, src + 80u64, 160u64)
        rawWriteU64(dst + 224u64, rawReadU64(src + 16u64))
        rawWriteU64(dst + 232u64, rawReadU64(src + 8u64))
    } else {
        rawMemCopy(dst, src + 24u64, 160u64)
        rawWriteU64(dst + 80u64, rawReadU64(src + 16u64))
        rawWriteU64(dst + 160u64, rawReadU64(src + 8u64))
    }
    return rawReadU64(wrapper + EH_SLOT_OFF_LANDING_PAD)
}
