import std.runtime.*

main(args: Array<String>): Int64 {
    if (args.size > 0) { return if (getMaxHeapSize() == 6 * 1024 * 1024) { 0 } else { 3 } }
    if (getMaxHeapSize() != 64 * 1024 * 1024) { return 4 }
    try {
        let bytes = Array<Byte>(Int64(getMaxHeapSize()) + 1, repeat: 1)
        println(bytes.size)
        return 1
    } catch (_: OutOfMemoryError) {
        println("caught OutOfMemoryError")
    }
    let worker = spawn {
        // Exhaust capacity with individually legal requests. Keep the
        // surviving arrays live and check them after the failed retry.
        let n = Int64(getMaxHeapSize()) / (8 * 1024 * 1024) + 1
        let slots = Array<Array<Byte>>(n, { _ => Array<Byte>() })
        var filled = 0
        try {
            for (i in 0..n) {
                slots[i] = Array<Byte>(8 * 1024 * 1024 - 16, repeat: UInt8(i))
                filled++
            }
        } catch (_: OutOfMemoryError) {
            gc(heavy: true)
        }
        var intact = filled > 0 && filled < n
        for (i in 0..filled) {
            if (slots[i][0] != UInt8(i)) { intact = false }
        }
        intact
    }
    if (!worker.get()) { return 2 }
    gc(heavy: true)
    return 0
}
