// A task keeps its local objects while it sleeps inside a region and other
// tasks open and close regions on the same carrier.
class Cell<T> {
    var w: Int64
    init(this @local!, w: Int64) { exclave { this.w = w } }
}

func read<T>(c: Cell<T> @local!): Int64 { c.w }

func hold<T>(tag: Int64, fail: Bool): Int64 {
    let c: Cell<T> @local! = Cell<T>(tag) @local!
    for (i in 0..3) {
        sleep(Duration.millisecond * (1 + (tag + i) % 3))
        if (read<T>(c) != tag) { return 1 }
    }
    if (fail) { throw Exception("leave the region open") }
    return 0
}

func worker(id: Int64): Int64 {
    var bad = 0
    for (round in 0..20) {
        let tag = id * 1000 + round
        try {
            bad += hold<Int64>(tag, round % 5 == 4)
        } catch (_: Exception) {
            if (round % 5 != 4) { bad++ }
        }
    }
    // Exit with an exception that only the future observes.
    if (id % 4 == 3 && bad == 0) { return hold<Int64>(id, true) }
    return bad
}

// A native thread has its own task handle, and its regions end with the thread.
class Block<T> {
    var w: VArray<Int64, $512>
    init(this @local!, w: Int64) { exclave { this.w = VArray<Int64, $512>(repeat: w) } }
}

func last<T>(b: Block<T> @local!): Int64 { b.w[511] }

func nest<T>(depth: Int64): Int64 {
    let b: Block<T> @local! = Block<T>(depth) @local!
    if (depth == 0) { throw Exception("leave every region open") }
    let r = nest<T>(depth - 1)
    return r + last<T>(b)
}

var caught = 0

@C
func visit(_: CPointer<Unit>): CPointer<Unit> {
    try {
        nest<Int64>(99)
    } catch (e: Exception) {
        if (e.message == "leave every region open") { caught++ }
    }
    return CPointer<Unit>()
}

foreign func pthread_create(id: CPointer<UInt64>, attr: CPointer<Unit>, fn: CFunc<(CPointer<Unit>) -> CPointer<Unit>>,
    arg: CPointer<Unit>): Int32
foreign func pthread_join(id: UInt64, result: CPointer<Unit>): Int32

// Each thread leaves 800 KiB of regions open. All open regions together may
// hold 256 MiB, so memory that outlives its thread makes an allocation fail.
func nativeThreads(): Int64 {
    for (i in 1..=1000) {
        var id = 0u64
        if (unsafe { pthread_create(inout id, CPointer<Unit>(), visit, CPointer<Unit>()) } != 0) { return 3 }
        if (unsafe { pthread_join(id, CPointer<Unit>()) } != 0) { return 4 }
        if (caught != i) { return 5 }
    }
    return 0
}

main(args: Array<String>): Int64 {
    if (args.size > 0) { return nativeThreads() }
    for (_ in 0..4) {
        let tasks = Array<Future<Int64>>(64, { id => spawn { worker(id) } })
        for (id in 0..tasks.size) {
            try {
                if (tasks[id].get() != 0) { return 1 }
            } catch (_: Exception) {
                if (id % 4 != 3) { return 2 }
            }
        }
    }
    return 0
}
