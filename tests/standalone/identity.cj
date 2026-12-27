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
    println("distinct thread IDs = ${ids.size}")
    return if (ids.size == 17) { 0 } else { 2 }
}
