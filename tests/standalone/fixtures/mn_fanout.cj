import std.runtime.*
import std.sync.*

main(): Int64 {
    let gate = Mutex()
    gate.lock()
    let count = 10000
    let tasks = Array<Future<Int64>>(count, { i =>
        spawn {
            let witness = Array<Int64>(4, repeat: i + 1)
            synchronized(gate) { witness[3] }
        }
    })
    while (getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    let native = getNativeThreadCount()
    gc(heavy: false)
    gc(heavy: true)
    gate.unlock()
    var sum = 0
    for (task in tasks) { sum += task.get() }
    println("tasks=${count} native=${native} sum=${sum}")
    return if (native >= 1 && native <= 4 && sum == count * (count + 1) / 2) { 0 } else { 1 }
}
