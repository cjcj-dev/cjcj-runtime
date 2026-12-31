// Runs with CJCJ_RT_LOCKDEP=strict. Every short-lived mutex has a consistent order with
// `outer`, but later ones reuse the memory of dead ones and use the opposite order.
// The compiler inlines uncontended locks, so each checked lock is contended by a helper.
import std.sync.*
import std.runtime.*

func lockContended(m: Mutex): Unit {
    let held = AtomicBool(false)
    let helper = spawn {
        m.lock()
        held.store(true)
        sleep(Duration.microsecond * 300)
        m.unlock()
    }
    while (!held.load()) { sleep(Duration.microsecond * 10) }
    m.lock()
    helper.get()
}

func takeFree(m: Mutex): Unit {
    while (!m.tryLock()) { sleep(Duration.microsecond * 10) }
}

main(): Int64 {
    let outer = Mutex()
    for (round in 0..6) {
        for (_ in 0..150) {
            let inner = Mutex()
            let (first, second) = if (round % 2 == 0) { (inner, outer) } else { (outer, inner) }
            takeFree(first)
            // Some mutexes are collected and moved while they are held.
            if (round > 3) { gc(heavy: false) }
            lockContended(second)
            second.unlock()
            first.unlock()
        }
        gc(heavy: true)
        gc(heavy: true)
    }
    return 0
}
