import std.runtime.*

@FastNative
foreign func CJ_CJThreadStackGuardGet(): UInt64

// Exercise the full C2N stub at both ends of the recursion.
foreign func getpid(): Int32

// Recheck the live compiler guard after each frame. The continuation must
// survive growth, suspension, and returning all the way to the first frame.
func descend(n: Int64, initial: UInt64): Int64 {
    let guard = unsafe { CJ_CJThreadStackGuardGet() }
    if (guard == 0 || guard > initial || n > 100000) { return -1 }
    if (n == 0 && unsafe { getpid() } <= 0) { return -1 }
    if (initial - guard >= 1024 * 1024 - 8192) {
        if (unsafe { getpid() } <= 0) { return -1 }
        sleep(Duration.millisecond)
        return n
    }
    let result = descend(n + 1, initial)
    return if (result == n + 1) { n } else { -1 }
}

main(): Int64 {
    let baseline = getThreadCount()
    for (_ in 0..3) {
        let tasks = Array<Future<Int64>>(96, { _ =>
            spawn { descend(0, unsafe { CJ_CJThreadStackGuardGet() }) }
        })
        for (task in tasks) {
            if (task.get() != 0) { return 1 }
        }
        while (getThreadCount() > baseline) { sleep(Duration.millisecond) }
        gc(heavy: true)
    }
    println("288 recursive tasks grew past 1 MiB and joined")
    return 0
}
