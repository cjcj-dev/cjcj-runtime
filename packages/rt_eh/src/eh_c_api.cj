// Layer 3c (`rt_eh`) — Unmangled `@C` ABI exports (`CJCJ_MCC_*` / `CJCJ_MRT_*`).
//
// Exact signature parity with `ExceptionManager.h` / `CompilerCalls.h` / `SignalManager.h`.

package rt_eh

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_GetExceptionWrapper(): UInt64 {
    return ehGetThreadWrapper()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_ThrowException(exRef: UInt64): UInt64 {
    return ehRecordThrow(exRef)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_PostThrowException(wrapper: UInt64): Unit {
    ehClearWrapper(wrapper)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_FillInStackTrace(outPcsAddr: UInt64, maxFrames: Int64): Int64 {
    return unwindCapturePcs(0u64, outPcsAddr, maxFrames, true)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_DecodeStackTrace(
    pc: UInt64,
    nameBuf: CPointer<UInt8>,
    nameCap: Int64,
    fileBuf: CPointer<UInt8>,
    fileCap: Int64
): UInt64 {
    return unwindDecodePc(pc, nameBuf, nameCap, fileBuf, fileCap)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_SafepointPageInit(): UInt64 {
    return safepointPageInit()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_SafepointPageArm(): Bool {
    return safepointPageArm()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_SafepointPageDisarm(): Bool {
    return safepointPageDisarm()
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_ClassifySegvFault(
    siAddr: UInt64,
    siCode: Int32,
    stackGuardBase: UInt64,
    stackGuardSize: UInt64
): Int32 {
    return classifySegvFault(siAddr, siCode, stackGuardBase, stackGuardSize)
}
