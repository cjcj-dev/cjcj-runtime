// The public ABI returns managed arrays. The EH decoders operate on
// caller-owned native buffers, never on the TypeInfo passed by the caller.
package rt_api

import rt_eh.{ehMccFillInStackTraceRaw, ehMccDecodeStackTraceRaw}
import rt_mem.{rawMemCopy, rawWriteU32, rawWriteU64, rawReadU64}
import rt_zgc_cycle.{zMccNewArray64, zMccNewArray8}
import rt_obj.{ARRAY_HEADER_SIZE}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtFillTrace(arrayTi: UInt64, _: UInt64): UInt64 {
    var frames = VArray<UInt64, $192>(repeat: 0u64)
    let data = UInt64(unsafe { CPointer<UInt64>(inout frames).toUIntNative() })
    let length = 3 * ehMccFillInStackTraceRaw(data, 64)
    let result = zMccNewArray64(arrayTi, length)
    if (result != 0u64) {
        rawMemCopy(result + UInt64(ARRAY_HEADER_SIZE), data, UInt64(length) * 8u64)
    }
    return result
}

@C
public struct RtTraceData {
    public var className: UInt64 = 0u64
    public var methodName: UInt64 = 0u64
    public var fileName: UInt64 = 0u64
    public var line: UInt64 = 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func traceBytes(ti: UInt64, src: UInt64, length: UInt64): UInt64 {
    let result = zMccNewArray8(ti, Int64(length))
    if (result != 0u64) {
        rawMemCopy(result + UInt64(ARRAY_HEADER_SIZE), src, length)
    }
    return result
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtDecodeTrace(ip: UInt64, pc: UInt64, desc: UInt64, ti: UInt64): RtTraceData {
    var buffers = VArray<UInt8, $1536>(repeat: 0u8)
    var meta = VArray<UInt64, $4>(repeat: 0u64)
    let buf = UInt64(unsafe { CPointer<UInt8>(inout buffers).toUIntNative() })
    let info = UInt64(unsafe { CPointer<UInt64>(inout meta).toUIntNative() })
    let _ = ehMccDecodeStackTraceRaw(ip, pc, desc, buf, 512, buf + 512u64, 512, buf + 1024u64, 512, info)
    var result = RtTraceData()
    result.className = traceBytes(ti, buf, meta[1])
    result.methodName = traceBytes(ti, buf + 512u64, meta[2])
    result.fileName = traceBytes(ti, buf + 1024u64, meta[3])
    result.line = meta[0]
    return result
}

@FastNative
foreign func calloc(count: UInt64, bytes: UInt64): UInt64
@FastNative
foreign func free(ptr: UInt64): Unit

// Trace consumers free each name separately. Only the current carrier can
// be walked without a suspended mutator's saved unwind context.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MCC_InitCJthreadStackInfo(cap: UInt32, mutator: UInt64, pcs: UInt64,
    methods: UInt64, files: UInt64, lines: UInt64): Int32 {
    if (cap == 0u32 || pcs == 0u64 || methods == 0u64 || files == 0u64 || lines == 0u64) { return -1i32 }
    if (mutator != 0u64) {
        let tls = unsafe { rtCarrierTls() }
        if (tls == 0u64 || rawReadU64(tls + 8u64) != mutator) { return -1i32 }
    }
    var frames = VArray<UInt64, $45>(repeat: 0u64)
    var meta = VArray<UInt64, $4>(repeat: 0u64)
    let data = UInt64(unsafe { CPointer<UInt64>(inout frames).toUIntNative() })
    let info = UInt64(unsafe { CPointer<UInt64>(inout meta).toUIntNative() })
    let count = ehMccFillInStackTraceRaw(data, 15)
    var i = 0i64
    while (i < count) {
        let method = unsafe { calloc(1u64, UInt64(cap) + 1u64) }
        let file = unsafe { calloc(1u64, UInt64(cap) + 1u64) }
        if (method == 0u64 || file == 0u64) {
            unsafe { free(method); free(file) }
            break
        }
        let ip = frames[3 * i]
        let _ = ehMccDecodeStackTraceRaw(ip, frames[3 * i + 1], frames[3 * i + 2],
            0u64, 0, method, Int64(cap), file, Int64(cap), info)
        rawWriteU32(pcs + UInt64(i) * 4u64, UInt32(ip))
        rawWriteU64(methods + UInt64(i) * 8u64, method)
        rawWriteU64(files + UInt64(i) * 8u64, file)
        rawWriteU32(lines + UInt64(i) * 4u64, UInt32(meta[0]))
        i += 1
    }
    return Int32(i)
}
