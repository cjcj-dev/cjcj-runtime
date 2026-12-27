import std.sync.*
import std.runtime.*

main(): Int64 {
    let lock = Mutex()
    let sum = Array<Int64>(1, repeat: 0)
    for (_ in 0..8) {
        let tasks = Array<Future<Unit>>(8, { _ =>
            spawn {
                for (_ in 0..500) {
                    synchronized(lock) { sum[0] += 1 }
                }
            }
        })
        for (task in tasks) { task.get() }
        gc(heavy: true)
    }
    println("mutex count = ${sum[0]}")
    return if (sum[0] == 32000) { 0 } else { 1 }
}
