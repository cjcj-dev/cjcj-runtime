import std.sync.*

main(): Int64 {
    let lock = Mutex()
    let changed = synchronized(lock) { lock.condition() }
    let turn = Array<Int64>(1, repeat: 0)
    let worker = spawn {
        for (_ in 0..500) {
            synchronized(lock) {
                while (turn[0] % 2 == 0) { changed.wait() }
                turn[0] += 1
                changed.notify()
            }
        }
    }
    for (_ in 0..500) {
        synchronized(lock) {
            while (turn[0] % 2 != 0) { changed.wait() }
            turn[0] += 1
            changed.notify()
        }
    }
    worker.get()
    println("condition turns = ${turn[0]}")
    return if (turn[0] == 1000) { 0 } else { 1 }
}
