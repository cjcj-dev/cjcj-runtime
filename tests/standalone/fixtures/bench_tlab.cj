// Compile once with cjc -O2 and alternate runtimes via LD_LIBRARY_PATH.
// Run with cjHeapSize=256MB cjProcessorNum=32. Each task allocates 32 MiB
// in 256-byte arrays including headers and keeps its last 32 arrays live.
import std.runtime.*
import std.time.*

main(): Int64 {
    let workers = 32
    let rounds = 131072
    let heap = getMaxHeapSize()
    let cycles = getGCCount()
    let start = MonoTime.now()
    let tasks = Array<Future<Int64>>(workers, { w =>
        spawn {
            let ring = Array<Array<Byte>>(32, { _ => Array<Byte>() })
            var sum = 0
            for (i in 0..rounds) {
                let v = UInt8((i + w) % 128)
                let buf = Array<Byte>(240, repeat: v)
                ring[i % 32] = buf
                sum += Int64(buf[239])
            }
            for (i in 0..32) {
                if (ring[i][0] != UInt8((rounds - 32 + i + w) % 128)) { return -1 }
            }
            sum
        }
    })
    var total = 0
    for (task in tasks) { total += task.get() }
    let ns = (MonoTime.now() - start).toNanoseconds()
    println("ns=${ns} gc=${getGCCount() - cycles} heap=${heap} sum=${total}")
    return if (total == 127 * workers * rounds / 2 && heap == 268435456) { 0 } else { 1 }
}
