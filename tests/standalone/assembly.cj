// Exercise the scheduler, exception and finalizer entry points in the installed runtime.
import std.runtime.*
import std.sync.*

let finalized = AtomicInt64(0)

class Tracked {
    let number: Int64
    public init(i: Int64) { number = i }
    ~init() { finalized.fetchAdd(1) }
}

func allocate(): Int64 {
    var sum = 0
    for (i in 0..128) { sum += Tracked(i).number }
    return sum
}

func recurse(n: Int64): Int64 {
    if (n == -1) { return 0 }
    return recurse(n + 1) + (n & 1)
}

main(): Int64 {
    println("Hello")
    let lock = Mutex()
    let counter = Array<Int64>(1, repeat: 0)
    let tasks = Array<Future<Unit>>(4, { _ => spawn {
        for (_ in 0..1000) { synchronized(lock) { counter[0] += 1 } }
    }})
    for (t in tasks) { t.get() }
    println("spawn + Mutex = ${counter[0]}")
    if (counter[0] != 4000) { return 1 }

    try {
        throw Exception("ok")
    } catch (e: Exception) {
        if (e.message != "ok") { return 2 }
        println("try/catch ok")
    }
    try {
        let _ = recurse(0)
        return 3
    } catch (_: StackOverflowError) {
        println("StackOverflowError ok")
    }

    let answer = exclusiveScope { 42 }
    println("exclusiveScope = ${answer}")
    if (answer != 42) { return 4 }

    if (allocate() != 8128) { return 5 }
    // Finalizers run asynchronously on a separate worker.
    for (_ in 0..100) {
        gc(heavy: true)
        if (finalized.load() == 128) { break }
        sleep(Duration.millisecond * 10)
    }
    println("finalized = ${finalized.load()}")
    return if (finalized.load() == 128) { 0 } else { 6 }
}
