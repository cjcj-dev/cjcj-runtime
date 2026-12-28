import std.collection.ArrayList
import std.runtime.*

var keep = ArrayList<Array<UInt8>>()

func fill(): Unit {
    for (i in 0..1000) {
        keep.add(Array<UInt8>(1024, repeat: UInt8(i % 127)))
    }
}

main(): Int64 {
    let start = getAllocatedHeapSize()
    fill()
    let before = getAllocatedHeapSize()
    let growth = before - start
    if (growth < 1000 * 1024 || growth > 1250 * 1024) { return 1 }
    keep.add(Array<UInt8>(96, repeat: 1))
    let after = getAllocatedHeapSize()
    if (after - before < 112 || after - before >= 1024 || keep.size != 1001) { return 2 }

    keep.clear()
    keep = ArrayList<Array<UInt8>>()
    gc(heavy: true)
    let cleared = getAllocatedHeapSize()
    if (after - cleared < 1000 * 1024) { return 3 }

    let tasks = Array<Future<Bool>>(4, { worker =>
        spawn {
            let slots = Array<Array<UInt8>>(32, { _ => Array<UInt8>() })
            for (i in 0..4096) {
                slots[i % 32] = Array<UInt8>(1024, repeat: UInt8(worker))
                if (worker == 0 && i == 2048) { gc(heavy: true) }
                let used = getAllocatedHeapSize()
                if (used < 0 || used > getUsedHeapSize()) { return false }
            }
            slots[0][0] == UInt8(worker)
        }
    })
    for (task in tasks) {
        if (!task.get()) { return 4 }
    }
    println("growth=${growth} tiny=${after - before} before GC=${after} after GC=${cleared} concurrent reads=16384")
    return 0
}
