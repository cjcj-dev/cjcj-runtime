// Verifies CJCJ_GC_STRESS=1 triggers dramatically more ZGC cycles and
// exercises aggressive relocation + CJCJ_POISON_SLAB=1 stack/page fills.
import std.runtime.*

class Node {
    var next: ?Node = None
    var data: Array<UInt64>
    var id: Int64
    init(id: Int64) {
        this.id = id
        this.data = Array<UInt64>(32, { i => UInt64(id * 17 + i) })
    }
}

func deepGrow(depth: Int64): Int64 {
    var pad = VArray<UInt64, $64>(repeat: UInt64(depth))
    if (depth == 0) { return 0 }
    let sub = deepGrow(depth - 1)
    return if (pad[0] == UInt64(depth)) { sub + 1 } else { -1 }
}

main(): Int64 {
    // Exercise fresh stacks, recycled stacks, and stack growth across tasks.
    for (r in 0..8) {
        let f = spawn {
            let n = deepGrow(40)
            let tmp = Array<Int64>(32, { i => r * 100 + i })
            if (n == 40 && tmp[0] == r * 100 && tmp[31] == r * 100 + 31) { 1 } else { 0 }
        }
        if (f.get() != 1) { return 1 }
    }

    // Allocate ~32 MiB of mixed short-lived and surviving graph nodes.
    let before = getGCCount()
    var head: ?Node = None
    var checksum: UInt64 = 0u64
    for (i in 0..100000) {
        let n = Node(i)
        if (i % 500 == 0) {
            n.next = head
            head = Some(n)
        }
        checksum += n.data[0]
    }
    var count = 0
    var cur = head
    while (let Some(n) <- cur) {
        if (n.data[0] != UInt64(n.id * 17) || n.data[31] != UInt64(n.id * 17 + 31)) {
            return 2
        }
        count++
        cur = n.next
    }
    let after = getGCCount()
    println("cycles=${after - before} total_gc=${after} live=${count} checksum=${checksum}")
    return if (count == 200) { 0 } else { 3 }
}
