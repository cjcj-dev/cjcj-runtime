// Comprehensive Unit & Live-Unwind Test Suite for `rt_eh`
// (`stack_unwind.cj`, `exception_state.cj`, `signal_safepoint.cj`,
// `frame_unwind.cj`)
// via Direct Pure-Cangjie ABI.

package rt_eh_test

import rt_eh.*
import rt_loader.{loaderRegisterImage, loaderUnregisterImage}
import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}
import rt_sys.{sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}

foreign func _CJMetadataStart(): Unit

var g_passed: Int64 = 0
var g_failed: Int64 = 0

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_eh_test: ${name}")
    }
}

func checkEqI32(name: String, actual: Int32, expected: Int32): Unit {
    if (actual == expected) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_eh_test: ${name}: expected ${expected}, got ${actual}")
    }
}

func testBoundedTraceDecodingAndDumpRecovery(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap bounded dump test page", r.isOk())
    let page = r.valU64()
    let lite = page
    let trace = page + 128u64

    // A zero begin and a truncated lite vector must terminate without a frame read.
    rawWriteU64(lite, 0u64)
    rawWriteU64(lite + 8u64, page + 2048u64)
    check("null lite begin produces no end", ehLiteVectorEnd(lite) == 0u64)
    rawWriteU64(lite, page + 2048u64)
    rawWriteU64(lite + 8u64, page + 2056u64)
    check("truncated liteFrameInfos stops at the begin", ehLiteVectorEnd(lite) == page + 2048u64)
    rawWriteU64(lite + 8u64, page + 2048u64 + 48u64 + 8u64)
    check("liteFrameInfos ignores a trailing partial triple", ehLiteVectorEnd(lite) == page + 2048u64 + 48u64)

    // The exception wrapper owns the vector at offset 80. Dumping it must
    // leave the fold marker visible to the next reporter.
    let wrapper = page + 512u64
    let frames = page + 2048u64
    rawWriteU64(wrapper + 80u64, frames)
    rawWriteU64(wrapper + 88u64, frames + 32u64)
    rawWriteU64(frames + 24u64, 1u64)
    for (_ in 0..2) {
        ehDumpTrace(0u64, wrapper, 0u64)
        check("dump preserves folded trace", rawReadU64(wrapper + 88u64) == frames + 32u64 &&
            rawReadU64(frames + 24u64) == 1u64)
    }

    // A short and an unaligned StackTraceElement vector must not walk to equality.
    rawWriteU64(trace, page + 2304u64)
    rawWriteU64(trace + 8u64, page + 2312u64)
    check("truncated StackTraceElement vector stops at the begin", ehTraceVectorEnd(trace) == page + 2304u64)
    rawWriteU64(trace + 8u64, page + 2385u64)
    check("unaligned StackTraceElement vector keeps only complete frames",
        ehTraceVectorEnd(trace) == page + 2384u64)
    check("null trace handle is an empty vector", ehTraceVectorIsEmpty(0u64))
    rawWriteU64(trace, page + 3000u64)
    rawWriteU64(trace + 8u64, page + 2999u64)
    check("malformed trace handle is empty", ehTraceVectorIsEmpty(trace))

    // The registered-handler branch is selected only when the native lock reports a handler.
    check("registered uncaught handler selects dispatch", ehShouldDispatchUncaught(1u64))
    check("missing uncaught handler keeps dump path", !ehShouldDispatchUncaught(0u64))
    let _ = sysMunmap(page, 4096u64)
}

func bufToString(buf: Array<UInt8>): String {
    var sb = StringBuilder()
    for (b in buf) {
        if (b == 0u8) {
            break
        }
        sb.append(Rune(UInt32(b)))
    }
    return sb.toString()
}

// Non-trivial nested call chain routed through mutable indirect function slots so `-O2`
// cannot inline the frames away during live frame-pointer unwinding verification.
var g_callL3: (UInt64, Int64) -> Int64 = ehChainLevel3
var g_callL2: (UInt64, Int64) -> Int64 = ehChainLevel2
var g_callL1: (UInt64, Int64) -> Int64 = ehChainLevel1

func ehChainLevel3(pcsAddr: UInt64, salt: Int64): Int64 {
    let n = unwindCapturePcs(0u64, pcsAddr, 32, true)
    if (salt == 999999) {
        println("never ${n}")
    }
    return n
}

func ehChainLevel2(pcsAddr: UInt64, salt: Int64): Int64 {
    let r = g_callL3(pcsAddr, salt + 1)
    return r + (salt & 0)
}

func ehChainLevel1(pcsAddr: UInt64, salt: Int64): Int64 {
    let r = g_callL2(pcsAddr, salt + 1)
    return r + (salt & 0)
}

func testLiveStackUnwindAndDecode(): Unit {
    let f: CFunc<() -> Unit> = _CJMetadataStart
    let hdr = UInt64(unsafe { CPointer<UInt8>(f) }.toUIntNative())
    let _ = loaderRegisterImage(hdr)

    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap pcs buffer", r.isOk())
    let pcsAddr = r.valU64()

    let count = g_callL1(pcsAddr, 7)
    check("captured >= 3 managed frames", count >= 3)

    let nameBuf = Array<UInt8>(256, repeat: 0u8)
    let fileBuf = Array<UInt8>(256, repeat: 0u8)
    var sawL1 = false
    var sawL2 = false
    var sawL3 = false
    var sawFile = false

    var i: Int64 = 0
    while (i < count) {
        let pc = rawReadU64(pcsAddr + UInt64(i) * 8u64)
        unsafe {
            let hn = acquireArrayRawData(nameBuf)
            let hf = acquireArrayRawData(fileBuf)
            let desc = unwindDecodePc(pc, hn.pointer, 256, hf.pointer, 256)
            releaseArrayRawData(hf)
            releaseArrayRawData(hn)
            if (desc != 0u64) {
                let nm = bufToString(nameBuf)
                let fnm = bufToString(fileBuf)
                if (nm.contains("ehChainLevel1")) { sawL1 = true }
                if (nm.contains("ehChainLevel2")) { sawL2 = true }
                if (nm.contains("ehChainLevel3")) { sawL3 = true }
                if (fnm.contains("rt_eh_test.cj")) { sawFile = true }
            }
        }
        i = i + 1
    }
    check("decoded ehChainLevel3 in live stack trace", sawL3)
    check("decoded ehChainLevel2 in live stack trace", sawL2)
    check("decoded ehChainLevel1 in live stack trace", sawL1)
    check("decoded rt_eh_test.cj filename in live stack trace", sawFile)

    let _ = sysMunmap(pcsAddr, 4096u64)
    let _ = loaderUnregisterImage(hdr)
}

func testExceptionWrapperAndThreadIsolation(): Unit {
    let f: CFunc<() -> Unit> = _CJMetadataStart
    let hdr = UInt64(unsafe { CPointer<UInt8>(f) }.toUIntNative())
    let _ = loaderRegisterImage(hdr)

    let w1 = ehGetThreadWrapper()
    let w2 = ehGetThreadWrapper()
    check("wrapper non-null", w1 != 0u64)
    check("wrapper stable for same thread", w1 == w2)

    let fakeExObj = 0x1234_5678_9ABC_0000u64
    let _ = ehRecordThrow(fakeExObj)
    check("exRef recorded", rawReadU64(w1 + EH_SLOT_OFF_EX_REF) == fakeExObj)
    check("throwCount == 1", rawReadU64(w1 + EH_SLOT_OFF_THROW_COUNT) == 1u64)
    check("traceCount > 0 on throw", rawReadU64(w1 + EH_SLOT_OFF_TRACE_COUNT) > 0u64)
    check("topManagedPC non-zero", rawReadU64(w1 + EH_SLOT_OFF_TOP_MANAGED_PC) != 0u64)

    // Spawned thread must get a distinct wrapper slot when running on a different OS tid
    let childFut = spawn {
        let cw = ehGetThreadWrapper()
        let _ = ehRecordThrow(0xCAFE_BABEu64)
        let rec = rawReadU64(cw + EH_SLOT_OFF_EX_REF)
        ehClearWrapper(cw)
        return rec
    }
    check("child thread recorded its own exRef", childFut.get() == 0xCAFE_BABEu64)

    // Clear main wrapper
    ehClearWrapper(w1)
    check("exRef cleared after PostThrowException", rawReadU64(w1 + EH_SLOT_OFF_EX_REF) == 0u64)
    check("traceCount cleared after PostThrowException", rawReadU64(w1 + EH_SLOT_OFF_TRACE_COUNT) == 0u64)

    let _ = loaderUnregisterImage(hdr)
}

func testSafepointPageAndSegvClassifier(): Unit {
    let page = safepointPageInit()
    check("safepoint page allocated", page != 0u64)
    check("safepoint initially disarmed", !safepointPageIsArmed())
    // Disarmed page must be readable without fault
    check("disarmed safepoint page reads 0", rawReadU64(page) == 0u64)

    check("arm safepoint page succeeds", safepointPageArm())
    check("safepoint is armed", safepointPageIsArmed())

    // Fault classification across all 5 cases
    let guardBase = 0x7FFF_0000_0000u64
    let guardSize = 16384u64
    checkEqI32(
        "classify safepoint poll fault",
        classifySegvFault(page + 16u64, SIG_SEGV_ACCERR, guardBase, guardSize),
        FAULT_SAFEPOINT_POLL
    )
    checkEqI32(
        "classify stack overflow guard fault",
        classifySegvFault(guardBase + 128u64, SIG_SEGV_ACCERR, guardBase, guardSize),
        FAULT_STACK_OVERFLOW
    )
    checkEqI32(
        "classify null deref (si_addr=0, SEGV_MAPERR)",
        classifySegvFault(0u64, SIG_SEGV_MAPERR, guardBase, guardSize),
        FAULT_NULL_DEREF
    )
    checkEqI32(
        "classify non-canonical (si_addr=0, SI_KERNEL=128)",
        classifySegvFault(0u64, SIG_SI_KERNEL, guardBase, guardSize),
        FAULT_NON_CANONICAL
    )
    checkEqI32(
        "classify unknown random fault",
        classifySegvFault(0x5555_0000_1234u64, SIG_SEGV_MAPERR, guardBase, guardSize),
        FAULT_UNKNOWN
    )

    check("disarm safepoint page succeeds", safepointPageDisarm())
    check("safepoint disarmed again", !safepointPageIsArmed())
    check("re-disarmed safepoint page readable", rawReadU64(page) == 0u64)
    safepointPageDestroy()
}

func testEhScanLsdaAndPersonalityStubs(): Unit {
    // `ehEndCatch` and `ehPersonalityV0` must execute with zero heap / zero faults.
    ehEndCatch()
    checkEqI32("ehPersonalityV0 == 0", ehPersonalityV0(), 0i32)

    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap synthetic LSDA page", r.isOk())
    let page = r.valU64()

    // Cleanup-only DWARF LSDA with `@TType Encoding = 0xFF (DW_EH_PE_omit)` — no classInfoOffset ULEB!
    //   +0: lpStartEncoding = 0xFF
    //   +1: ttypeEncoding   = 0xFF (DW_EH_PE_omit)
    //   +2: callSiteEncoding = 0x01 (ULEB128)
    //   +3: callSiteTableLength = 4
    //   +4..+7: start=0x10, len=0x20, lp=0x50, action=0 (cleanup)
    rawWriteU8(page + 0u64, 0xFFu8)
    rawWriteU8(page + 1u64, 0xFFu8)
    rawWriteU8(page + 2u64, 0x01u8)
    rawWriteU8(page + 3u64, 4u8)
    rawWriteU8(page + 4u64, 0x10u8)
    rawWriteU8(page + 5u64, 0x20u8)
    rawWriteU8(page + 6u64, 0x50u8)
    rawWriteU8(page + 7u64, 0x00u8)

    let lsdaPtr = unsafe { CPointer<UInt8>() + Int64(page) }
    let outIdxPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(page + 256u64)) }
    let outLpPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(page + 264u64)) }
    let isCaught = ehScanLsda(lsdaPtr, 0x400000u64, 0x400018u64, 0u64, outIdxPtr, outLpPtr)
    check("DW_EH_PE_omit cleanup isCaught == false", !isCaught)
    check("DW_EH_PE_omit cleanup landingPad == 0x400050", rawReadU64(page + 264u64) == 0x400050u64)

    let _ = sysMunmap(page, 4096u64)
}

// Frame classification and unwinding over a synthetic frame table and synthetic stack
// memory. PCs that need a C++ service (managed-code lookup) are covered by the live tests.
func testFrameClassifyAndUnwind(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap frame table page", r.isOk())
    let page = r.valU64()
    rawWriteU64(page, 0x1000u64) // N2C stub
    rawWriteU64(page + 8u64, 0x1100u64) // full exclusive stub
    // Stub ranges in table order, and the frame type each one means.
    let types: Array<UInt32> = [9u32, 3u32, 3u32, 8u32, 6u32, 5u32, 14u32]
    for (i in 0..7) {
        let start = 0x2000u64 + UInt64(i) * 0x100u64
        rawWriteU64(page + 16u64 + UInt64(i) * 16u64, start)
        rawWriteU64(page + 24u64 + UInt64(i) * 16u64, start + 0x40u64)
    }
    rawWriteU64(page + 128u64, !23u64) // saved context 24 bytes below the frame address
    let _ = ehBindFrameTable(page)

    let context = page + 0x400u64
    let caller = page + 0x480u64
    let stream = page + 0x500u64
    let fa = page + 0x700u64
    let info = context + 8u64
    let frame = info + 8u64
    rawWriteU64(frame + 16u64, fa)
    var stubsOk = true
    for (i in 0..7) {
        let start = 0x2000u64 + UInt64(i) * 0x100u64
        rawWriteU8(stream + 32u64, 1u8)
        rawWriteU64(frame + 24u64, start + 0x20u64)
        let _ = ehStreamClassify(stream, context)
        stubsOk = stubsOk && rawReadU32(info + 56u64) == types[i] && rawReadU8(stream + 32u64) == 0u8
    }
    check("each stub range yields its frame type and clears the reliable flag", stubsOk)
    check("no N2C context counted for stub frames", rawReadU32(stream) == 0u32)

    rawWriteU64(frame + 24u64, 0x2040u64)
    check("stub range includes its end", ehFrameIsExclusive(frame) == 1u64)
    rawWriteU64(frame + 24u64, 0x2000u64)
    check("stub range excludes its start", ehFrameIsExclusive(frame) == 0u64)
    rawWriteU64(frame + 24u64, 0x2440u64)
    check("C2R range excludes its end", ehFrameIsC2R(frame) == 0u64)

    rawWriteU64(fa, 0xAAA0u64)
    rawWriteU64(fa + 8u64, 0xBBB0u64)
    rawWriteU64(fa - 24u64, 0xCCC0u64) // saved pc
    rawWriteU64(fa - 16u64, 0xDDD0u64) // saved frame address
    rawWriteU32(fa - 8u64, 2u32) // RISKY
    rawWriteU64(frame + 24u64, 0x1000u64)
    rawWriteU32(stream + 16u64, 1u32) // the callee was managed
    let _ = ehStreamClassify(stream, context)
    check("N2C frame is typed and counted", rawReadU32(info + 56u64) == 2u32 && rawReadU32(stream) == 1u32)
    check("risky saved context leaves the reliable flag clear", rawReadU8(stream + 32u64) == 0u8)
    check("N2C unwind reports success", ehContextUnwind(context, caller) == 1u64)
    check("risky N2C unwind takes the saved context",
        rawReadU64(caller + 40u64) == 0xCCC0u64 && rawReadU64(caller + 32u64) == 0xDDD0u64)
    check("N2C caller context is reliable", rawReadU32(caller + 88u64) == 1u32)

    rawWriteU32(fa - 8u64, 1u32) // RELIABLE
    let _ = ehStreamClassify(stream, context)
    check("reliable saved context sets the reliable flag", rawReadU8(stream + 32u64) == 1u8)
    let _ = ehContextUnwind(context, caller)
    check("reliable N2C unwind follows the frame pointer",
        rawReadU64(caller + 40u64) == 0xBBB0u64 && rawReadU64(caller + 32u64) == 0xAAA0u64)

    let _ = ehContextEnterNative(context, 0x1234u64, fa)
    check("native entry records pc, frame and RISKY",
        rawReadU64(frame + 24u64) == 0x1234u64 && rawReadU64(frame + 16u64) == fa &&
        rawReadU32(context + 88u64) == 2u32)
    check("anchor frame matches by frame address", ehFrameIsAnchor(frame, fa) == 1u64)
    check("other frame is not the anchor", ehFrameIsAnchor(frame, fa + 16u64) == 0u64)
    let _ = ehContextEnterManaged(context)
    check("managed entry clears the frame and is RELIABLE",
        rawReadU64(frame + 24u64) == 0u64 && rawReadU64(frame + 16u64) == 0u64 &&
        rawReadU32(context + 88u64) == 1u32)
    check("empty frame is an anchor", ehFrameIsAnchor(frame, fa) == 1u64)

    let _ = ehBindFrameTable(0u64)
    let _ = sysMunmap(page, 4096u64)
}

func testRecordedStreamAndRebase(): Unit {
    let r = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap frame table page", r.isOk())
    let page = r.valU64()
    let stream = page
    let frames = page + 1024u64
    let vector = page + 2048u64
    let info = stream + 48u64
    // Two recorded frames, no register map
    rawWriteU64(vector, frames)
    rawWriteU64(vector + 8u64, frames + 144u64)
    rawWriteU64(stream + 456u64, vector)
    rawWriteU64(frames + 24u64, 0x1000u64)
    rawWriteU64(frames + 32u64, 0x2000u64)
    rawWriteU32(frames + 56u64, 1u32)
    rawWriteU64(frames + 72u64 + 16u64, 0x3300u64)
    rawWriteU64(frames + 72u64 + 24u64, 0x3000u64)
    rawWriteU32(frames + 72u64 + 56u64, 4u32)
    let _ = ehStreamStart(stream)
    check("recorded stream starts on the first frame", rawReadU8(stream + 136u64) == 0u8 &&
        rawReadU64(info + 24u64) == 0x1000u64 && rawReadU64(info + 32u64) == 0x2000u64 &&
        rawReadU32(info + 56u64) == 1u32)
    let _ = ehStreamNext(stream)
    check("recorded stream moves to the second frame", rawReadU8(stream + 136u64) == 0u8 &&
        rawReadU64(info + 24u64) == 0x3000u64 && rawReadU32(info + 56u64) == 4u32)

    rawWriteU64(stream + 8u64, 0x5000u64)
    rawWriteU64(stream + 144u64 + 8u64, 0x6000u64)
    rawWriteU64(stream + 144u64 + 16u64, 0x7000u64)
    rawWriteU8(stream + 144u64 + 272u64, 1u8)
    let _ = ehStreamRebase(stream, 0x10u64)
    check("rebase moves the anchor, frame and stack pointer", rawReadU64(stream + 8u64) == 0x5010u64 &&
        rawReadU64(info + 24u64) == 0x3010u64 && rawReadU64(info + 16u64) == 0x3310u64)
    check("rebase moves only recorded register slots", rawReadU64(stream + 152u64) == 0x6010u64 &&
        rawReadU64(stream + 160u64) == 0x7000u64)

    let _ = ehStreamNext(stream)
    check("recorded stream ends after the last frame", rawReadU8(stream + 136u64) == 1u8)
    let _ = ehStreamRebase(stream, 0x10u64)
    check("rebase of a finished stream moves only the anchor", rawReadU64(stream + 8u64) == 0x5020u64 &&
        rawReadU64(info + 24u64) == 0x3010u64)

    rawWriteU64(vector + 8u64, frames)
    rawWriteU64(stream + 472u64, 0u64)
    let _ = ehStreamStart(stream)
    check("empty recorded stream is done at once", rawReadU8(stream + 136u64) == 1u8)
    let _ = sysMunmap(page, 4096u64)
}

var g_ehImplicitRaisedKind: UInt64 = 0u64

@C
func ehTestImplicitRaiserCb(kind: UInt64, a1: UInt64, a2: UInt64): UInt64 {
    let _ = a1
    let _ = a2
    g_ehImplicitRaisedKind = kind + 100u64
    return g_ehImplicitRaisedKind
}

func testStandaloneMccEhThrowCatchStackTraceAndRaiser(): Unit {
    let f: CFunc<() -> Unit> = _CJMetadataStart
    let hdr = UInt64(unsafe { CPointer<UInt8>(f) }.toUIntNative())
    let _ = loaderRegisterImage(hdr)

    // 1. Standalone Throw -> GetExceptionWrapper -> PostThrowException (BeginCatch) -> EndCatch
    let w = ehMccGetExceptionWrapper()
    check("ehMccGetExceptionWrapper non-null", w != 0u64)
    let _ = ehMccThrowException(0xDEAD_C0DEu64)
    check("ehMccThrowException stored exRef", rawReadU64(w + EH_SLOT_OFF_EX_REF) == 0xDEAD_C0DEu64)
    check("ehMccThrowException captured trace frames", rawReadU64(w + EH_SLOT_OFF_TRACE_COUNT) > 0u64)
    let caught = ehMccPostThrowException(w)
    check("ehMccPostThrowException returns thrown exRef", caught == 0xDEAD_C0DEu64)
    check("ehMccPostThrowException clears wrapper exRef", rawReadU64(w + EH_SLOT_OFF_EX_REF) == 0u64)
    ehEndCatch()
    check("ehPersonalityV0 == 0", ehPersonalityV0() == 0i32)

    // 2. RegisterImplicitExceptionRaisers + invoke
    let cb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = ehTestImplicitRaiserCb
    let _ = ehMccRegisterImplicitExceptionRaisers(UInt64(CPointer<Unit>(cb).toUIntNative()))
    check("ehGetImplicitExceptionRaiser matches",
        ehGetImplicitExceptionRaiser() == UInt64(CPointer<Unit>(cb).toUIntNative()))
    let r = ehInvokeImplicitExceptionRaiser(7u8)
    check("ehInvokeImplicitExceptionRaiser ran callback", r == 107u64 && g_ehImplicitRaisedKind == 107u64)
    let _ = ehMccRegisterImplicitExceptionRaisers(0u64)

    // 3. FillInStackTraceRaw + DecodeStackTraceRaw on live frames
    let pg = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    check("mmap trace decode page", pg.isOk())
    let base = pg.valU64()
    let triples = base
    let nFrames = ehMccFillInStackTraceRaw(triples, 16)
    check("ehMccFillInStackTraceRaw captured >= 1 managed frame", nFrames >= 1)
    let ip0 = rawReadU64(triples)
    let st0 = rawReadU64(triples + 8u64)
    let fd0 = rawReadU64(triples + 16u64)
    let clsBuf = base + 1024u64
    let mthBuf = base + 1280u64
    let fileBuf = base + 1536u64
    let metaBuf = base + 1792u64
    let ok = ehMccDecodeStackTraceRaw(ip0, st0, fd0, clsBuf, 256, mthBuf, 256, fileBuf, 256, metaBuf)
    check("ehMccDecodeStackTraceRaw decoded top frame", ok)
    check("decoded method length > 0", rawReadU64(metaBuf + 16u64) > 0u64)
    let _ = sysMunmap(base, 4096u64)
    let _ = loaderUnregisterImage(hdr)
}

main(): Int64 {
    testLiveStackUnwindAndDecode()
    testExceptionWrapperAndThreadIsolation()
    testSafepointPageAndSegvClassifier()
    testEhScanLsdaAndPersonalityStubs()
    testFrameClassifyAndUnwind()
    testRecordedStreamAndRebase()
    testBoundedTraceDecodingAndDumpRecovery()
    testStandaloneMccEhThrowCatchStackTraceAndRaiser()
    println("[rt_eh_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
