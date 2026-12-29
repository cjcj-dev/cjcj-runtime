import std.runtime.*

foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

var callback: (UInt64) -> UInt64 = { value => value }

@C
func foreignEntry(value: UInt64): UInt64 {
    return callback(value)
}

main(): Int64 {
    let captured = Array<UInt64>(32, { i => UInt64(i) + 100u64 })
    callback = { value =>
        let owner = Thread.currentThread
        let data = Array<UInt64>(1024, { i => value + UInt64(i) })
        let before = getGCCount()
        try {
            gc(heavy: true)
            throw Exception("foreign callback")
        } catch (e: Exception) {
            if (e.message == "foreign callback" && getGCCount() > before && owner.id == Thread.currentThread.id) {
                return data[1023] + captured[Int64(value)]
            }
        }
        return 0u64
    }
    for (i in 0..8) {
        var id = 0u64
        var result = 0u64
        unsafe {
            if (pthread_create(CPointer<UInt64>(inout id), 0u64, foreignEntry, UInt64(i)) != 0) { return 1 }
            if (pthread_join(id, CPointer<UInt64>(inout result)) != 0) { return 2 }
        }
        if (result != 1123u64 + 2u64 * UInt64(i)) { return 3 }
    }
    println("PASS mn_foreign")
    return 0
}
