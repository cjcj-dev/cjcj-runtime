import std.sync.*

// Tasks and timers must make progress before main starts.
private let STATIC_INIT_SUM: Int64 = { =>
    let f1 = spawn { =>
        var acc: Int64 = 0
        for (i in 1..=100) {
            acc += i
        }
        return acc
    }
    let f2 = spawn { =>
        let m = Mutex()
        var v: Int64 = 0
        synchronized(m) {
            v = 42
        }
        return v
    }
    let done = AtomicInt64(0)
    let t = Timer.once(Duration.millisecond * 5, { =>
        done.store(1)
    })
    while (done.load() == 0) {
        sleep(Duration.millisecond)
    }
    t.cancel()
    return f1.get() + f2.get() + done.load()
}()

main(): Int64 {
    return if (STATIC_INIT_SUM == 5093 && exclusiveScope { 42 } == 42) { 0 } else { 1 }
}
