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

main(): Int64 {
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
