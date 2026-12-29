import std.convert.*
import std.runtime.*
import std.sync.*
import std.time.*

@FastNative
foreign func raise(sig: Int32): Int32

// The driver samples /proc while the whole process is stopped at each barrier.
func checkpoint(): Unit {
    unsafe { raise(19) }
}

func fanout(count: Int64): Int64 {
    let baseline = getThreadCount()
    let gate = Mutex()
    let arrived = AtomicInt64(0)
    gate.lock()
    checkpoint()
    let start = MonoTime.now()
    let tasks = Array<Future<Int64>>(count, { i =>
        spawn {
            arrived.fetchAdd(1)
            synchronized(gate) { i + 1 }
        }
    })
    while (arrived.load() < count) { sleep(Duration.millisecond) }
    while (getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    println("parked=${count} create+park_ns=${elapsed} tasks/s=${count * 1000000000 / elapsed}")
    checkpoint()
    gc(heavy: true)
    let wake = MonoTime.now()
    gate.unlock()
    var sum = 0
    for (task in tasks) { sum += task.get() }
    while (getThreadCount() > baseline) { sleep(Duration.millisecond) }
    println("wake+join_ns=${(MonoTime.now() - wake).toNanoseconds()} sum=${sum}")
    return if (sum == count * (count + 1) / 2 && getBlockingThreadCount() == 0) { 0 } else { 1 }
}

main(args: Array<String>): Int64 {
    let rc = fanout(Int64.parse(args[0]))
    gc(heavy: true)
    checkpoint()
    return rc
}
