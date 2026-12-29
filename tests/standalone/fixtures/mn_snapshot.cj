import std.sync.*

func matchesSnapshot(info: ThreadSnapshot, thread: Thread, state: String): Bool {
    return info.id == thread.id && info.name == thread.name &&
        info.state.toString() == state && info.stackTrace.size > 0
}

main(): Int64 {
    let caller = Thread.currentThread
    caller.name = "snapshot caller"
    if (!matchesSnapshot(ThreadSnapshot.dumpCurrentThread(), caller, "Running")) { return 1 }

    // Hold one task at a known park point while another runs on a second worker.
    let gate = Semaphore(1)
    gate.acquire()
    let parked = spawn { gate.acquire() }
    parked.thread.name = "parked"
    let started = AtomicBool(false)
    let stop = AtomicBool(false)
    let active = spawn {
        started.store(true)
        while (!stop.load()) {}
    }
    active.thread.name = "active"
    while (!started.load() || parked.thread.state.toString() != "Pending") {
        sleep(Duration.millisecond)
    }
    let all = ThreadSnapshot.dumpAllThreads()
    stop.store(true)
    gate.release()
    active.get()
    parked.get()

    var seenCaller = false
    var seenActive = false
    var seenParked = false
    for (info in all) {
        if (matchesSnapshot(info, caller, "Running")) { seenCaller = true }
        if (matchesSnapshot(info, active.thread, "Running")) { seenActive = true }
        if (matchesSnapshot(info, parked.thread, "Pending")) { seenParked = true }
    }
    if (all.size != 3 || !seenCaller || !seenActive || !seenParked) {
        for (info in all) { println(info) }
        return 2
    }

    // Future completion can precede the scheduler retiring its descriptor.
    for (_ in 0..100) {
        let remaining = ThreadSnapshot.dumpAllThreads()
        if (remaining.size == 1 && matchesSnapshot(remaining[0], caller, "Running")) {
            println("PASS mn_snapshot")
            return 0
        }
        sleep(Duration.millisecond)
    }
    return 3
}
