import std.collection.*

main(): Int64 {
    let ids = HashSet<Int64>()
    ids.add(Thread.currentThread.id)
    let workers = Array<Future<Int64>>(16, { _ =>
        spawn { Thread.currentThread.id }
    })
    for (worker in workers) {
        let id = worker.get()
        if (id != worker.thread.id || ids.contains(id)) { return 1 }
        ids.add(id)
    }
    // Sequential tasks can reuse a single carrier. Each must still have
    // its own managed identity, including after later tasks have run.
    for (_ in 0..64) {
        let worker = spawn { Thread.currentThread.id }
        let id = worker.get()
        if (id != worker.thread.id || ids.contains(id)) { return 2 }
        ids.add(id)
    }
    for (worker in workers) {
        if (worker.get() != worker.thread.id) { return 3 }
    }
    println("distinct thread IDs = ${ids.size}")
    return if (ids.size == 81) { 0 } else { 4 }
}
