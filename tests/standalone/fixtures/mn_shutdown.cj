import std.runtime.*
import std.sync.*

foreign func FiniCJRuntime(): Int32

let finalizing = AtomicBool(false)
let active = AtomicBool(false)
let stop = AtomicBool(false)

class Pending {
    ~init() {
        finalizing.store(true)
        while (!stop.load()) { sleep(Duration.millisecond) }
    }
}

func createPending(): Unit {
    for (_ in 0..16) { let _ = Pending() }
}

// Returning from main must not join work that depends on main, or dismantle
// the scheduler and image roots beneath a still-running finalizer.
main(): Int64 {
    createPending()
    let peer = spawn {
        active.store(true)
        while (!stop.load()) { sleep(Duration.millisecond) }
    }
    for (_ in 0..100) {
        gc(heavy: true)
        if (active.load() && finalizing.load()) {
            if (unsafe { FiniCJRuntime() } == 0) { return 1 }
            gc(heavy: true)
            println("PASS mn_shutdown")
            return 0
        }
        sleep(Duration.millisecond)
    }
    stop.store(true)
    peer.get()
    return 2
}
