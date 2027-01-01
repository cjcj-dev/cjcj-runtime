// Last-resort report for an exception that no managed frame can take.
package rt_eh

import rt_sys.sysWrite
import rt_obj.{stateWordBitsTypeInfoAddr, rtObjGetTypeName}
import rt_mem.rawReadU64

@FastNative
foreign func abort(): Unit

// Enough to name the culprit; a runaway recursion would print thousands of frames.
const UNCAUGHT_MAX_FRAMES: UInt64 = 64u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehWriteError(addr: UInt64, len: UInt64): Unit {
    if (addr == 0u64) { return }
    var done = 0u64
    while (done < len) {
        let r = unsafe { sysWrite(2i32, CPointer<UInt8>() + Int64(addr + done), len - done) }
        if (r.isErr() || r.raw <= 0) { return }
        done += UInt64(r.raw)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehWriteDecimal(value: UInt64): Unit {
    var digits = VArray<UInt8, $20>(repeat: 0u8)
    var i: Int64 = 20
    var v = value
    while (i > 0) {
        i -= 1
        digits[i] = UInt8(48u64 + v % 10u64)
        v = v / 10u64
        if (v == 0u64) { break }
    }
    let base = UInt64(unsafe { CPointer<UInt8>(inout digits).toUIntNative() })
    ehWriteError(base + UInt64(i), UInt64(20 - i))
}

// Writes one frame as "\n\t at Class::method(file:line)".
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehWriteUncaughtFrame(pc: UInt64): Unit {
    // "\\n\\t at ", "::(:)
    var at: VArray<UInt8, $6> = [10, 9, 32, 97, 116, 32]
    var marks: VArray<UInt8, $5> = [58, 58, 40, 58, 41]
    var cls = VArray<UInt8, $512>(repeat: 0u8)
    var method = VArray<UInt8, $1024>(repeat: 0u8)
    var file = VArray<UInt8, $256>(repeat: 0u8)
    var meta = VArray<UInt64, $4>(repeat: 0u64)
    unsafe {
        let clsAddr = UInt64(CPointer<UInt8>(inout cls).toUIntNative())
        let methodAddr = UInt64(CPointer<UInt8>(inout method).toUIntNative())
        let fileAddr = UInt64(CPointer<UInt8>(inout file).toUIntNative())
        let metaAddr = UInt64(CPointer<UInt64>(inout meta).toUIntNative())
        let mark = UInt64(CPointer<UInt8>(inout marks).toUIntNative())
        if (!ehMccDecodeStackTraceRaw(pc, 0u64, 0u64, clsAddr, 512, methodAddr, 1024, fileAddr, 256, metaAddr)) { return }
        // Compiler helpers such as "__cj$exception_tail_helper" only raise the exception.
        if (meta[2] > 5u64 && method[0] == 95u8 && method[1] == 95u8 && method[2] == 99u8 && method[3] == 106u8 &&
            method[4] == 36u8) { return }
        ehWriteError(UInt64(CPointer<UInt8>(inout at).toUIntNative()), 6u64)
        if (meta[1] != 0u64) {
            ehWriteError(clsAddr, meta[1])
            ehWriteError(mark, 2u64)
        }
        ehWriteError(methodAddr, meta[2])
        ehWriteError(mark + 2u64, 1u64)
        ehWriteError(fileAddr, meta[3])
        ehWriteError(mark + 3u64, 1u64)
        ehWriteDecimal(meta[0])
        ehWriteError(mark + 4u64, 1u64)
    }
}

// Names the exception and the frames it left, then ends the process like a fatal error.
// Runs without a managed caller to return to: no heap allocation, and no wrapper is fine.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehAbortUncaught(ex: UInt64): Unit {
    // "An exception has occurred:\n"
    var head: VArray<UInt8, $27> = [65, 110, 32, 101, 120, 99, 101, 112, 116, 105, 111, 110, 32, 104, 97, 115, 32, 111, 99, 99, 117, 114, 114, 101, 100, 58, 10]
    var end: VArray<UInt8, $1> = [10]
    ehWriteError(UInt64(unsafe { CPointer<UInt8>(inout head).toUIntNative() }), 27u64)
    if (ex != 0u64) {
        let name = unsafe { rtObjGetTypeName(CPointer<Unit>(CPointer<UInt8>() + Int64(stateWordBitsTypeInfoAddr(rawReadU64(ex))))) }
        let addr = UInt64(name.toUIntNative())
        ehWriteError(addr, ehFindCStrLen(addr, 4096u64))
    }
    let wrapper = ehGetThreadWrapper()
    if (wrapper != 0u64) {
        let recorded = rawReadU64(wrapper + EH_SLOT_OFF_TRACE_COUNT)
        let count = if (recorded < UNCAUGHT_MAX_FRAMES) { recorded } else { UNCAUGHT_MAX_FRAMES }
        var i = 0u64
        while (i < count) {
            ehWriteUncaughtFrame(rawReadU64(wrapper + EH_SLOT_OFF_TRACE_PCS + i * 8u64))
            i += 1u64
        }
    }
    ehWriteError(UInt64(unsafe { CPointer<UInt8>(inout end).toUIntNative() }), 1u64)
    unsafe { abort() }
}
