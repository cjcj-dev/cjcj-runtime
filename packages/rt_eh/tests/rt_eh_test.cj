// Comprehensive Unit & Live-Unwind Test Suite for `rt_eh`
// (`stack_unwind.cj`, `exception_state.cj`, `signal_safepoint.cj`, `eh_c_api.cj`).

package rt_eh_test

import rt_eh.*
import rt_loader.{CJCJ_MRT_LibraryOnLoad, CJCJ_MRT_LibraryUnLoad}
import rt_mem.{rawReadU64}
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
    let n = unsafe { CJCJ_MCC_FillInStackTrace(pcsAddr, 32) }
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
    unsafe { CJCJ_MRT_LibraryOnLoad(hdr, true) }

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
            let desc = CJCJ_MCC_DecodeStackTrace(pc, hn.pointer, 256, hf.pointer, 256)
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
    unsafe { CJCJ_MRT_LibraryUnLoad(hdr) }
}

func testExceptionWrapperAndThreadIsolation(): Unit {
    let f: CFunc<() -> Unit> = _CJMetadataStart
    let hdr = UInt64(unsafe { CPointer<UInt8>(f) }.toUIntNative())
    unsafe { CJCJ_MRT_LibraryOnLoad(hdr, true) }

    let w1 = unsafe { CJCJ_MCC_GetExceptionWrapper() }
    let w2 = unsafe { CJCJ_MCC_GetExceptionWrapper() }
    check("wrapper non-null", w1 != 0u64)
    check("wrapper stable for same thread", w1 == w2)

    let fakeExObj = 0x1234_5678_9ABC_0000u64
    let _ = unsafe { CJCJ_MCC_ThrowException(fakeExObj) }
    check("exRef recorded", rawReadU64(w1 + EH_SLOT_OFF_EX_REF) == fakeExObj)
    check("throwCount == 1", rawReadU64(w1 + EH_SLOT_OFF_THROW_COUNT) == 1u64)
    check("traceCount > 0 on throw", rawReadU64(w1 + EH_SLOT_OFF_TRACE_COUNT) > 0u64)
    check("topManagedPC non-zero", rawReadU64(w1 + EH_SLOT_OFF_TOP_MANAGED_PC) != 0u64)

    // Spawned thread must get a distinct wrapper slot when running on a different OS tid
    let childFut = spawn {
        let cw = unsafe { CJCJ_MCC_GetExceptionWrapper() }
        let _ = unsafe { CJCJ_MCC_ThrowException(0xCAFE_BABEu64) }
        let rec = rawReadU64(cw + EH_SLOT_OFF_EX_REF)
        unsafe { CJCJ_MCC_PostThrowException(cw) }
        return rec
    }
    check("child thread recorded its own exRef", childFut.get() == 0xCAFE_BABEu64)

    // Clear main wrapper
    unsafe { CJCJ_MCC_PostThrowException(w1) }
    check("exRef cleared after PostThrowException", rawReadU64(w1 + EH_SLOT_OFF_EX_REF) == 0u64)
    check("traceCount cleared after PostThrowException", rawReadU64(w1 + EH_SLOT_OFF_TRACE_COUNT) == 0u64)

    unsafe { CJCJ_MRT_LibraryUnLoad(hdr) }
}

func testSafepointPageAndSegvClassifier(): Unit {
    let page = unsafe { CJCJ_MRT_SafepointPageInit() }
    check("safepoint page allocated", page != 0u64)
    check("safepoint initially disarmed", !safepointPageIsArmed())
    // Disarmed page must be readable without fault
    check("disarmed safepoint page reads 0", rawReadU64(page) == 0u64)

    check("arm safepoint page succeeds", unsafe { CJCJ_MRT_SafepointPageArm() })
    check("safepoint is armed", safepointPageIsArmed())

    // Fault classification across all 5 cases
    let guardBase = 0x7FFF_0000_0000u64
    let guardSize = 16384u64
    checkEqI32(
        "classify safepoint poll fault",
        unsafe { CJCJ_MRT_ClassifySegvFault(page + 16u64, SIG_SEGV_ACCERR, guardBase, guardSize) },
        FAULT_SAFEPOINT_POLL
    )
    checkEqI32(
        "classify stack overflow guard fault",
        unsafe { CJCJ_MRT_ClassifySegvFault(guardBase + 128u64, SIG_SEGV_ACCERR, guardBase, guardSize) },
        FAULT_STACK_OVERFLOW
    )
    checkEqI32(
        "classify null deref (si_addr=0, SEGV_MAPERR)",
        unsafe { CJCJ_MRT_ClassifySegvFault(0u64, SIG_SEGV_MAPERR, guardBase, guardSize) },
        FAULT_NULL_DEREF
    )
    checkEqI32(
        "classify non-canonical (si_addr=0, SI_KERNEL=128)",
        unsafe { CJCJ_MRT_ClassifySegvFault(0u64, SIG_SI_KERNEL, guardBase, guardSize) },
        FAULT_NON_CANONICAL
    )
    checkEqI32(
        "classify unknown random fault",
        unsafe { CJCJ_MRT_ClassifySegvFault(0x5555_0000_1234u64, SIG_SEGV_MAPERR, guardBase, guardSize) },
        FAULT_UNKNOWN
    )

    check("disarm safepoint page succeeds", unsafe { CJCJ_MRT_SafepointPageDisarm() })
    check("safepoint disarmed again", !safepointPageIsArmed())
    check("re-disarmed safepoint page readable", rawReadU64(page) == 0u64)
    safepointPageDestroy()
}

main(): Int64 {
    testLiveStackUnwindAndDecode()
    testExceptionWrapperAndThreadIsolation()
    testSafepointPageAndSegvClassifier()
    println("[rt_eh_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
