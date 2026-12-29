// Compile once with cjc -O2 and run under each runtime with cjProcessorNum=8.
// The previous hash discarded address bits above bit 17 of the receiver.
// Space twelve TypeInfos 256 KiB apart so every method had one probe window.
import std.time.*

@FastNative
foreign func CJ_MCC_GetMTableAndOuterTI(ti: UInt64, itf: UInt64, index: UInt64, out: UInt64): UInt64

const STRIDE = 32768
const PAIRS = 12
const CALLS = 500000

func dispatch(base: UInt64, worker: Int64): Bool {
    var outer = 0u64
    let out = unsafe { UInt64(CPointer<UInt64>(inout outer).toUIntNative()) }
    for (i in 0..CALLS) {
        let k = (worker + i / 4) % PAIRS
        let ti = base + UInt64((k + 1) * STRIDE * 8)
        let index = UInt64(i % 4)
        let table = unsafe { CJ_MCC_GetMTableAndOuterTI(ti, base, index, out) }
        if (table != ti + 512u64 || outer != ti + index % 2u64 * 256u64) { return false }
    }
    return true
}

main(): Int64 {
    let words = Array<UInt64>((PAIRS + 2) * STRIDE, repeat: 0u64)
    let borrow = unsafe { acquireArrayRawData(words) }
    let base = UInt64(borrow.pointer.toUIntNative())
    words[1] = 129u64 // interface
    words[3] = 9200u64
    for (k in 0..PAIRS) {
        let offset = (k + 1) * STRIDE
        let ti = base + UInt64(offset * 8)
        words[offset + 1] = 128u64 // class
        words[offset + 3] = (1u64 << 48) | (9201u64 + UInt64(k)) // inherit count and UUID
        words[offset + 9] = ti + 256u64
        words[offset + 32] = ti + 320u64
        words[offset + 40] = 0x0004070100000000u64 // four methods, updated, fixed interface
        words[offset + 41] = ti
        words[offset + 42] = base
        words[offset + 44] = ti + 512u64
        for (i in 0..4) { words[offset + 68 + i] = ti + UInt64(i % 2) * 256u64 }
    }
    let start = MonoTime.now()
    let readers = Array<Future<Bool>>(8, { i => spawn { => dispatch(base, i) } })
    var valid = true
    for (reader in readers) { if (!reader.get()) { valid = false } }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    unsafe { releaseArrayRawData(borrow) }
    if (!valid) { return 1 }
    println("${CALLS * 8} aligned interface dispatches in ${elapsed} ns")
    return 0
}
