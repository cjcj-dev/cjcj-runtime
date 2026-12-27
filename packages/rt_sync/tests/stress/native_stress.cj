// Run as a separate executable against the installed standalone runtime.
// The unit tests use an independent rt_sync instance for synthetic STW pauses.
import std.collection.ArrayList
import std.runtime.{GC, getGCCount}
import std.sync.{AtomicInt64, Mutex, Monitor, MultiConditionMonitor, ConditionID}

const WORKERS = 12
const ROUNDS = 32
const INCREMENTS = 2000

class Rendezvous {
    let monitor = Monitor()
    let multi = MultiConditionMonitor()
    let ready: ConditionID
    let lock = Mutex()
    let waiting = AtomicInt64(0)
    var arrivals = 0
    var generation = 0
    var counter = 0

    init() {
        multi.lock()
        ready = multi.newCondition()
        multi.unlock()
    }

    func worker(start: Future<Int64>): Int64 {
        waiting.fetchAdd(1)
        if (start.get() != WORKERS) { return -1 }
        for (round in 0..ROUNDS) {
            for (_ in 0..INCREMENTS) {
                lock.lock()
                lock.lock()
                counter++
                lock.unlock()
                lock.unlock()
            }
            // Register while holding monitor so the coordinator cannot
            // broadcast before the last worker releases it in wait().
            monitor.lock()
            monitor.lock()
            multi.lock()
            arrivals++
            if (arrivals == WORKERS) { multi.notify(ready) }
            multi.unlock()
            while (generation == round) {
                if (!monitor.wait(timeout: Duration.second * 15)) {
                    monitor.unlock()
                    monitor.unlock()
                    return -1
                }
            }
            monitor.unlock()
            monitor.unlock()
        }
        return ROUNDS
    }

    func advance(round: Int64): Bool {
        multi.lock()
        while (arrivals != WORKERS) {
            if (!multi.wait(ready, timeout: Duration.second * 15)) {
                multi.unlock()
                return false
            }
        }
        arrivals = 0
        multi.unlock()
        monitor.lock()
        if (round % 4 == 0) { GC(heavy: true) }
        generation++
        monitor.notifyAll()
        monitor.unlock()
        return true
    }
}

main(): Int64 {
    let before = getGCCount()
    let state = Rendezvous()
    let start = spawn {
        while (state.waiting.load() < WORKERS) { sleep(Duration.millisecond) }
        GC()
        WORKERS
    }
    let jobs = ArrayList<Future<Int64>>()
    for (_ in 0..WORKERS) {
        jobs.add(spawn { state.worker(start) })
    }
    for (round in 0..ROUNDS) {
        if (round % 4 == 1) { GC() }
        if (!state.advance(round)) { return 1 }
    }
    for (job in jobs) {
        if (job.get() != ROUNDS) { return 2 }
    }
    let collections = getGCCount() - before
    println("GCs=${collections} workers=${WORKERS} rounds=${ROUNDS} counter=${state.counter}")
    if (collections == 0) { return 4 }
    return if (state.counter == WORKERS * ROUNDS * INCREMENTS) { 0 } else { 3 }
}
