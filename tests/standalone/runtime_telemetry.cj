// Check live M:N thread accounting and sample both sides of TLAB refills.
import std.runtime.*
import std.env.*
import std.sync.*

var last = Array<UInt8>()

func churn(count: Int64): Unit {
    for (i in 0..count) {
        last = Array<UInt8>(1024, repeat: UInt8(i % 100))
    }
}

main(): Int64 {
    let threads = getThreadCount()
    let native = getNativeThreadCount()
    if (threads < 1 || native < 1 || getBlockingThreadCount() != 0) { return 1 }

    let gate = Mutex()
    let done = AtomicBool(false)
    gate.lock()
    let task = spawn {
        synchronized(gate) { churn(32000) }
        done.store(true)
    }
    // Await the actual wait transition, even on a slow test host.
    for (_ in 0..1000) {
        if (getBlockingThreadCount() != 0) { break }
        sleep(Duration.millisecond)
    }
    let waiting = getThreadCount() == threads + 1 && getBlockingThreadCount() == 1 &&
        getNativeThreadCount() >= 1
    let count = getGCCount()
    var previous = getAllocatedHeapSize()
    var drops = 0
    gate.unlock()
    while (!done.load()) {
        let current = getAllocatedHeapSize()
        if (current < previous) { drops++ }
        previous = current
        sleep(Duration.millisecond)
    }
    task.get()
    if (!waiting || last[0] != 99) { return 2 }
    if (getGCCount() != count || drops != 0) { return 3 }
    for (_ in 0..1000) {
        if (getThreadCount() == threads) { break }
        sleep(Duration.millisecond)
    }
    if (getThreadCount() != threads || getBlockingThreadCount() != 0) { return 4 }

    // Verify M:N multiplexing is always active (never 1:1 OS threads),
    // even if a caller exports the removed CJCJ_SCHED_MODE=carrier knob.
    let mnGate = Mutex()
    mnGate.lock()
    let parked = Array<Future<Unit>>(16, { _ =>
        spawn { synchronized(mnGate) {} }
    })
    for (_ in 0..1000) {
        if (getBlockingThreadCount() >= 16) { break }
        sleep(Duration.millisecond)
    }
    let mnOk = getThreadCount() == threads + 16 && getBlockingThreadCount() == 16 &&
        (getVariable("cjProcessorNum").getOrDefault({ => "" }) != "2" || getNativeThreadCount() <= 4)
    mnGate.unlock()
    for (f in parked) { f.get() }
    if (!mnOk) { return 8 }

    gc(heavy: true)
    gc(heavy: true)
    let reclaimed = getGCFreedSize()
    if (reclaimed == 0) { return 5 }
    for (_ in 0..4) { gc(heavy: true) }
    if (getGCFreedSize() != reclaimed) { return 6 }

    let before = getGCCount()
    setGCThreshold(1)
    churn(16000)
    for (_ in 0..1000) {
        if (getGCCount() > before) { return 0 }
        sleep(Duration.millisecond)
    }
    return 7
}
