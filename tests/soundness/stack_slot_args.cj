// Regression test for StackMap `entry.stackSlotRow` (`SPSlotIdx`) scanning and repinning.
// Passes >10 reference arguments (overflowing register args onto `[caller + 16..56]` on
// x86_64 and `[caller + 16..40]` on aarch64) into a function whose prologue frame exceeds
// a 16 KiB initial M:N stack, forcing `CJ_MCC_StackGrowStub` while concurrent GC cycles
// aggressively mark and evacuate young pages (`CJCJ_COSTACK_KB=16 CJCJ_GC_STRESS=1`).
import std.runtime.*
import std.sync.*

class Box {
    public var tag: Int64
    public var data: Array<UInt64>
    public init(tag: Int64) {
        this.tag = tag
        this.data = Array<UInt64>(16, { i => UInt64(tag * 31 + i) })
    }
}

func checkBox(b: Box, expected: Int64): Bool {
    return b.tag == expected &&
        b.data[0] == UInt64(expected * 31) &&
        b.data[15] == UInt64(expected * 31 + 15)
}

// Large stack frame (>20 KiB) forces prologue `CJ_MCC_StackGrowStub` on a 16 KiB M:N stack
// before the 12 incoming reference arguments are copied out of `[caller + 16..]`.
func growWithTwelveRefArgs(
    a0: Box, a1: Box, a2: Box, a3: Box, a4: Box, a5: Box,
    a6: Box, a7: Box, a8: Box, a9: Box, a10: Box, a11: Box,
    base: Int64
): Int64 {
    var pad = VArray<UInt64, $2560>(repeat: UInt64(base))
    if (pad[0] != UInt64(base) || pad[2559] != UInt64(base)) { return -1 }
    if (!checkBox(a0, base + 0)) { return -2 }
    if (!checkBox(a1, base + 1)) { return -3 }
    if (!checkBox(a2, base + 2)) { return -4 }
    if (!checkBox(a3, base + 3)) { return -5 }
    if (!checkBox(a4, base + 4)) { return -6 }
    if (!checkBox(a5, base + 5)) { return -7 }
    if (!checkBox(a6, base + 6)) { return -8 }
    if (!checkBox(a7, base + 7)) { return -9 }
    if (!checkBox(a8, base + 8)) { return -10 }
    if (!checkBox(a9, base + 9)) { return -11 }
    if (!checkBox(a10, base + 10)) { return -12 }
    if (!checkBox(a11, base + 11)) { return -13 }
    return a0.tag + a1.tag + a2.tag + a3.tag + a4.tag + a5.tag +
        a6.tag + a7.tag + a8.tag + a9.tag + a10.tag + a11.tag
}

func runOneTask(seed: Int64): Int64 {
    let base = seed * 100
    // Allocate freshly and do NOT retain references in any caller-live local after the call,
    // so only `growWithTwelveRefArgs`'s `SPSlotIdx` stack arg slots keep a6..a11 alive.
    let sum = growWithTwelveRefArgs(
        Box(base + 0), Box(base + 1), Box(base + 2), Box(base + 3),
        Box(base + 4), Box(base + 5), Box(base + 6), Box(base + 7),
        Box(base + 8), Box(base + 9), Box(base + 10), Box(base + 11),
        base
    )
    let want = 12 * base + 66
    return if (sum == want) { 0 } else { sum }
}

main(): Int64 {
    let stop = AtomicBool(false)
    let gcWorker = spawn {
        var iter: Int64 = 0
        while (!stop.load()) {
            let k = iter
            let _ = Array<UInt64>(512, { i => UInt64(k + i) })
            if ((k & 7) == 0) {
                gc(heavy: false)
            }
            iter += 1
        }
        return iter
    }

    var failures: Int64 = 0
    for (wave in 0..16) {
        let futs = Array<Future<Int64>>(16, { j =>
            let id = wave * 16 + j + 1
            spawn { runOneTask(id) }
        })
        for (j in 0..16) {
            if (futs[j].get() != 0) {
                failures += 1
            }
        }
    }

    stop.store(true)
    let _ = gcWorker.get()
    return if (failures == 0) { 0 } else { 1 }
}
