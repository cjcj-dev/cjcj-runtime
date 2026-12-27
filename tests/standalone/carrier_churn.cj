// Run with cjHeapSize=512m. Several workers request a full collection
// while others refill their private eden pages and publish new references.
import std.runtime.*

class ChurnCell {
    let tag: Int64
    var data: Array<Int64>
    init(tag: Int64) {
        this.tag = tag
        data = Array<Int64>(128, repeat: tag)
    }
}

main(): Int64 {
    let before = getGCCount()
    let cells = Array<ChurnCell>(16, { i => ChurnCell(i) })
    for (round in 0..20) {
        let tasks = Array<Future<Int64>>(cells.size, { i =>
            spawn {
                let tag = round * cells.size + i
                let cell = ChurnCell(tag)
                cells[i] = cell
                for (k in 0..512) {
                    cell.data = Array<Int64>(128, repeat: tag + k)
                    if (i % 7 == 0 && k == 100 + i) { gc(heavy: true) }
                    if (cells[i].data[127] != tag + k) { return -1 }
                }
                cell.tag
            }
        })
        for (i in 0..tasks.size) {
            let tag = round * cells.size + i
            if (tasks[i].get() != tag || cells[i].tag != tag || cells[i].data[0] != tag + 511) {
                return 1
            }
        }
    }
    let cycles = getGCCount() - before
    println("320 carriers, ${cycles} collections")
    return if (cycles >= 60) { 0 } else { 2 }
}
