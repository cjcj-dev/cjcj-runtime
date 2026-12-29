// Compile once with cjc -O2. Run the same binary with each runtime on LD_LIBRARY_PATH.
import std.time.*

main(): Int64 {
    let bytes = Array<Byte>(64, repeat: 42u8)
    let rounds = 5000000
    var sum = 0u64
    let start = MonoTime.now()
    for (_ in 0..rounds) {
        unsafe {
            let data = acquireArrayRawData(bytes)
            sum += UInt64(data.pointer.read())
            releaseArrayRawData(data)
        }
    }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    if (sum != 42u64 * UInt64(rounds)) { return 1 }
    println("${rounds} pin pairs in ${elapsed} ns")
    return 0
}
