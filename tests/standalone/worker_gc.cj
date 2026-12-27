import std.runtime.*

main(): Int64 {
    let a = Array<Int64>(10000, { i => i * 2 })
    let tasks = Array<Future<Int64>>(4, { i =>
        spawn {
            var x = 0
            for (_ in 0..4) {
                gc(heavy: true)
                x += a[100 + i]
            }
            x
        }
    })
    var total = 0
    for (t in tasks) { total += t.get() }
    println("worker collections sum = ${total}")
    return if (total == 3248) { 0 } else { 1 }
}
