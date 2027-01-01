// A registered handler must replace the default disposition of a real OS signal.
// Without the OS action every kill() below terminates the process.
import std.env.getStdOut
import std.runtime.*
import std.sync.*
import std.collection.*

foreign func getpid(): Int32
foreign func kill(pid: Int32, sig: Int32): Int32

let hits = Array<AtomicInt64>(32, {_ => AtomicInt64(0)})
let declined = AtomicInt64(0)

func handle(sig: Int32): Bool {
    // Allocate, so that the handler really runs managed code with the GC active.
    let words = ArrayList<String>()
    for (i in 0..200) { words.add("signal ${sig} ${i}") }
    if (words.size == 200) { hits[Int64(sig)].fetchAdd(1) }
    true
}

// Declines the signal, which passes it on to the next handler.
func decline(_: Int32): Bool {
    declined.fetchAdd(1)
    false
}

// Nothing above these two can catch: a native thread calls them.
func explode(_: Int32): Bool { throw Exception("handler boom") }

@C
func escape(_: CPointer<Unit>): CPointer<Unit> { throw Exception("native boom") }

foreign func pthread_create(id: CPointer<UInt64>, attr: CPointer<Unit>, fn: CFunc<(CPointer<Unit>) -> CPointer<Unit>>,
    arg: CPointer<Unit>): Int32

func send(sig: Signal): Unit {
    if (unsafe { kill(getpid(), sig.value) } != 0) { throw Exception("kill ${sig.value}") }
}

func await(what: String, done: () -> Bool): Unit {
    for (_ in 0..500) {
        if (done()) { return }
        sleep(10 * Duration.millisecond)
    }
    throw Exception("timed out: ${what}")
}

main(args: Array<String>): Int64 {
    let sigs = [Signal.SIGINT, Signal.SIGTERM, Signal.SIGHUP, Signal(10, "SIGUSR1"), Signal(12, "SIGUSR2")]
    if (args.size > 0 && args[0] == "default") {
        // Every handler declines: the default action must terminate the process.
        registerSignalHandler(Signal.SIGTERM, decline)
        send(Signal.SIGTERM)
        sleep(5 * Duration.second)
        return 9
    }
    if (args.size > 0 && args[0] == "throws") {
        registerSignalHandler(Signal.SIGTERM, explode)
        send(Signal.SIGTERM)
        sleep(5 * Duration.second)
        return 9
    }
    if (args.size > 0 && args[0] == "native") {
        var id = 0u64
        if (unsafe { pthread_create(inout id, CPointer<Unit>(), escape, CPointer<Unit>()) } != 0) { return 8 }
        sleep(5 * Duration.second)
        return 9
    }
    if (args.size > 0 && args[0] == "external") {
        registerSignalHandler(Signal.SIGINT, handle)
        println("ready")
        getStdOut().flush()
        await("external SIGINT", { => hits[2].load() == 1 })
        return 0
    }
    for (s in sigs) { registerSignalHandler(s, handle) }
    // Idle workers.
    for (s in sigs) {
        send(s)
        await("signal ${s.value}", { => hits[Int64(s.value)].load() == 1 })
    }
    // Busy workers that allocate while signals arrive.
    let stop = AtomicBool(false)
    let busy = Array<Future<Unit>>(4, {_ => spawn {
        while (!stop.load()) {
            let l = ArrayList<Int64>()
            for (i in 0..1000) { l.add(i) }
        }
    }})
    for (i in 2..=100) {
        send(Signal.SIGINT)
        await("busy SIGINT ${i}", { => hits[2].load() == i })
    }
    stop.store(true)
    for (f in busy) { f.get() }
    // SIGCHLD is ignored by default. Declining it twice must keep the handler.
    let child = Signal(17, "SIGCHLD")
    registerSignalHandler(child, decline)
    for (i in 1..=2) {
        send(child)
        await("declined SIGCHLD ${i}", { => declined.load() == i })
    }
    println("signals ok")
    return 0
}
