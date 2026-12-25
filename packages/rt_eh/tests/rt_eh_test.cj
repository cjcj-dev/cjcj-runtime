// Comprehensive Unit & Live-Unwind Test Suite for `rt_eh`
// (`stack_unwind.cj`, `exception_state.cj`, `signal_safepoint.cj`)
// via Direct Pure-Cangjie ABI.

package rt_eh_test

import rt_eh.*
import rt_loader.{loaderRegisterImage, loaderUnregisterImage}
import rt_mem.{rawReadU64, rawWriteU8}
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

main(): Int64 {
    testLiveStackUnwindAndDecode()
    testExceptionWrapperAndThreadIsolation()
    testSafepointPageAndSegvClassifier()
    testEhScanLsdaAndPersonalityStubs()
    println("[rt_eh_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
