import std.runtime.*

class Item {
    let name: String
    init(i: Int64) { name = "item-${i}" }
}

main(): Int64 {
    let keep = Array<Item>(4096, { i => Item(i) })
    for (round in 0..12) {
        let temp = Array<Int64>(524288, { i => i + round })
        gc(heavy: true)
        if (temp[500000] != 500000 + round) { return 1 }
        for (i in 0..keep.size) {
            if (keep[i].name != "item-${i}") { return 2 }
        }
    }
    println("retained 4096 objects across 12 collections")
    return 0
}
