import std.convert.*
import std.runtime.*
import std.sync.*

// Read the same heap counters from both standalone builds, without adding
// benchmark-specific runtime entry points.
@FastNative
foreign func _CN12rt_zgc_cycle17zRuntimeBoundHeapHv(): UInt64
@FastNative
foreign func _CN12rt_zgc_cycle11zDriverStatHmm(h: UInt64, offset: UInt64): UInt64

func stat(offset: UInt64): UInt64 {
    unsafe { _CN12rt_zgc_cycle11zDriverStatHmm(_CN12rt_zgc_cycle17zRuntimeBoundHeapHv(), offset) }
}

func fingerprint(data: Array<Int64>): UInt64 {
    let borrow = unsafe { acquireArrayRawData(data) }
    let address = UInt64(borrow.pointer.toUIntNative())
    unsafe { releaseArrayRawData(borrow) }
    // Neither an ambiguous pointer nor a colored reference at the next poll.
    return address ^ 0xa5a5a5a5a5a5a5a5u64
}

var garbage = Array<Int64>()

func payload(i: Int64): Array<Int64> {
    garbage = Array<Int64>(256, repeat: i)
    return Array<Int64>(32, { j => i * 131 + j })
}

main(args: Array<String>): Int64 {
    let count = Int64.parse(args[0])
    let gate = Mutex()
    gate.lock()
    let tasks = Array<Future<Int64>>(count, { i =>
        spawn {
            let keep = Array<Int64>(8, repeat: i + 1)
            synchronized(gate) { keep[7] }
        }
    })
    while (getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    let data = Array<Array<Int64>>(2048, payload)
    let before = Array<UInt64>(data.size, { i => fingerprint(data[i]) })
    let done = AtomicBool(false)
    let wakes = AtomicInt64(0)
    let racers = Array<Future<Bool>>(32, { i =>
        spawn {
            let witness = Array<Int64>(32, repeat: i)
            var ok = true
            while (!done.load()) {
                sleep(Duration.microsecond * 100)
                if (witness[17] != i || data[i][7] != i * 131 + 7) { ok = false }
                wakes.fetchAdd(1)
            }
            ok
        }
    })
    while (wakes.load() < 32) { sleep(Duration.millisecond) }
    let start = wakes.load()
    let relocated = stat(416u64)
    let pauses = stat(368u64)
    // Unused (zero) header words in the baseline build.
    let marks = stat(1472u64)
    let repins = stat(1480u64)
    for (r in 0..4) { gc(heavy: r % 2 == 1) }
    let raced = wakes.load() - start
    done.store(true)
    let peak = stat(392u64)
    let pauseCount = stat(368u64) - pauses
    let markWins = stat(1472u64) - marks
    let repinWins = stat(1480u64) - repins
    let copies = stat(416u64) - relocated
    gate.unlock()
    var failures = 0
    for (racer in racers) { if (!racer.get()) { failures++ } }
    for (i in 0..count) { if (tasks[i].get() != i + 1) { failures++ } }
    var moved = 0
    for (i in 0..data.size) {
        if (before[i] != fingerprint(data[i])) { moved++ }
        for (j in 0..32) { if (data[i][j] != i * 131 + j) { failures++ } }
    }
    let bad = stat(464u64)
    println("parked=${count} prior_pauses=${pauses} pauses=${pauseCount} max_ns=${peak} wakes=${raced} " +
        "owner_marks=${markWins} owner_repins=${repinWins} relocated=${copies} moved=${moved} " +
        "failures=${failures} bad_refs=${bad}")
    if (args.size > 1 && args[1] == "candidate" && (markWins == 0u64 || repinWins == 0u64)) { return 2 }
    return if (pauseCount > 0 && raced > 0 && copies > 0 && moved > 0 && failures == 0 && bad == 0u64) { 0 } else { 1 }
}
