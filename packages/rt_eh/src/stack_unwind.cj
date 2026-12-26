// Layer 3c (`rt_eh`) — Frame-chain stack unwinder, stack-trace capture & LSDA landingpad bridge.
//
// C++ anchors:
//   - `UnwindStack/StackGrowStub` & frame-pointer walk (`push %rbp; mov %rsp, %rbp` on x86_64)
//   - `Exception/ExceptionManager.cpp` (`FillInStackTrace`, `DecodeStackTrace`)
//   - `Exception/EhTable.cpp` (`ScanEhTable` -> `rt_obj/eh_lsda.cj:scanEhTable`)
//
// Zero managed heap allocation, zero libc, 100% `@NoHeapAlloc` & `--freestanding`-clean.

package rt_eh

import rt_asm.{asmReadFp}
import rt_mem.{rawReadU64, rawWriteU64}
import rt_obj.{EhScanResult, TypeInfoRaw, scanEhTable, rtStackMapDecodeLineNum}
import rt_loader.{
    loaderFindFuncDesc,
    loaderFindFuncStart,
    funcDescEhTable,
    funcDescDecodeString,
    FuncDescDecodeResult,
    FUNC_DESC_STR_NAME,
    FUNC_DESC_STR_FILENAME
}

// Maximum frame size accepted when walking the FP chain (guards against jumping off-stack).
public const UNWIND_MAX_FRAME_STRIDE: UInt64 = 16777216u64 // 16 MiB
public const UNWIND_MAX_RAW_STEPS: Int64 = 256

// Pure-Cangjie bridge for StackMetadataHelper::GetLineNumber. Keeping this in
// rt_eh makes the ON UnwindStack build depend on one scalar ABI entrypoint
// instead of retaining a C++ metadata decoder translation unit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public unsafe func ehDecodeLineNumber(
    stackMapPtr: CPointer<UInt8>,
    startPC: UIntNative,
    framePC: UIntNative,
    hasStackPointerMap: Bool
): UInt32 {
    return rtStackMapDecodeLineNum(stackMapPtr, startPC, framePC, hasStackPointerMap)
}

// Walks the native frame-pointer chain starting from `startFp` (`0` => use caller's `asmReadFp()`).
// Writes up to `maxFrames` managed return-PCs (frames whose `pc - 1` maps to a registered
// `MFuncDesc` in `rt_loader`) into `outPcsAddr` (`UInt64[]`).
// If `managedOnly == false`, captures all valid return PCs along the chain.
// Returns the number of PCs written.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func unwindCapturePcs(
    startFp: UInt64,
    outPcsAddr: UInt64,
    maxFrames: Int64,
    managedOnly: Bool
): Int64 {
    if (outPcsAddr == 0u64 || maxFrames <= 0) {
        return 0
    }
    var fp = if (startFp != 0u64) { startFp } else { asmReadFp() }
    var count: Int64 = 0
    var steps: Int64 = 0
    while (fp != 0u64 && (fp & 7u64) == 0u64 && count < maxFrames && steps < UNWIND_MAX_RAW_STEPS) {
        let nextFp = rawReadU64(fp)
        let retPc = rawReadU64(fp + 8u64)
        if (retPc == 0u64) {
            break
        }
        let callSitePc = retPc - 1u64
        var keep = !managedOnly
        if (managedOnly) {
            keep = loaderFindFuncDesc(callSitePc) != 0u64
        }
        if (keep) {
            rawWriteU64(outPcsAddr + UInt64(count) * 8u64, callSitePc)
            count = count + 1
        }
        // Strict monotonic upward stack progression guard (stacks grow downward on x86_64/aarch64)
        if (nextFp <= fp || (nextFp - fp) > UNWIND_MAX_FRAME_STRIDE || (nextFp & 7u64) != 0u64) {
            break
        }
        fp = nextFp
        steps = steps + 1
    }
    return count
}

// Decodes a single captured PC into caller-provided `nameBuf` and `fileBuf` (NUL-terminated).
// Returns the `MFuncDesc` address (0 if `pc` is not in any registered image).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func unwindDecodePc(
    pc: UInt64,
    nameBuf: CPointer<UInt8>,
    nameCap: Int64,
    fileBuf: CPointer<UInt8>,
    fileCap: Int64
): UInt64 {
    let desc = loaderFindFuncDesc(pc)
    if (desc == 0u64) {
        if (nameCap > 0) {
            unsafe { nameBuf.write(0, 0u8) }
        }
        if (fileCap > 0) {
            unsafe { fileBuf.write(0, 0u8) }
        }
        return 0u64
    }
    let _: FuncDescDecodeResult = funcDescDecodeString(desc, FUNC_DESC_STR_NAME, nameBuf, nameCap)
    let _: FuncDescDecodeResult = funcDescDecodeString(desc, FUNC_DESC_STR_FILENAME, fileBuf, fileCap)
    return desc
}

// Queries the LSDA (`ehTable`) for a managed `returnPc` (`callSitePc + 1`) to find a landingpad.
// Bridges `rt_loader` (`loaderFindFuncDesc`, `loaderFindFuncStart`, `funcDescEhTable`) directly
// into `rt_obj`'s `scanEhTable`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehLookupLandingPad(callSitePc: UInt64, thrownTiAddr: UInt64): EhScanResult {
    var empty = EhScanResult()
    let desc = loaderFindFuncDesc(callSitePc)
    if (desc == 0u64) {
        return empty
    }
    let ehTblAddr = funcDescEhTable(desc)
    if (ehTblAddr == 0u64) {
        return empty
    }
    let startPc = loaderFindFuncStart(callSitePc)
    if (startPc == 0u64 || callSitePc < startPc) {
        return empty
    }
    let ehPtr = unsafe { CPointer<UInt8>() + Int64(ehTblAddr) }
    let tiPtr = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(thrownTiAddr)) }
    return unsafe { scanEhTable(ehPtr, UIntNative(startPc), UIntNative(callSitePc + 1u64), tiPtr) }
}

// Direct scalar-register LSDA scanner entry for `Exception/EhTable.cpp` (`EHTable::ScanEHTable`):
// scans `lsda` (`CJ_except_table`) for `(funcStartPC, returnPC, thrownTiAddr)`, writes
// `typeIndex` and `landingPad` into caller pointers (when non-null), and returns `isCaught`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehScanLsda(
    lsda: CPointer<UInt8>,
    funcStartPC: UInt64,
    returnPC: UInt64,
    thrownTiAddr: UInt64,
    outTypeIdx: CPointer<UInt64>,
    outLandingPad: CPointer<UInt64>
): Bool {
    let tiPtr = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(thrownTiAddr)) }
    let res = unsafe { scanEhTable(lsda, UIntNative(funcStartPC), UIntNative(returnPC), tiPtr) }
    if (!outTypeIdx.isNull()) {
        unsafe { outTypeIdx.write(0, res.typeIndex) }
    }
    if (!outLandingPad.isNull()) {
        unsafe { outLandingPad.write(0, UInt64(res.landingPad)) }
    }
    return res.isCaught
}
