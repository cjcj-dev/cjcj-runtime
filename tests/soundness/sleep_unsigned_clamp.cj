// Live regression test for Bug 5: syncSleepNanosUnsigned on M:N workers must
// clamp durations > Int64.Max instead of wrapping negative and returning immediately.
import std.sync.*

@FastNative
foreign func _CN6rt_api18rtApiTimeSleepNanoHm(ns: UInt64): UInt64

main(): Int64 {
    let returnedMinWrap = AtomicBool(false)
    let returnedMaxWrap = AtomicBool(false)
    let started = AtomicInt64(0)

    let _ = spawn {
        started.fetchAdd(1)
        let _ = unsafe { _CN6rt_api18rtApiTimeSleepNanoHm(0x8000_0000_0000_0000u64) }
        returnedMinWrap.store(true)
    }
    let _ = spawn {
        started.fetchAdd(1)
        let _ = unsafe { _CN6rt_api18rtApiTimeSleepNanoHm(0xFFFF_FFFF_FFFF_FFFFu64) }
        returnedMaxWrap.store(true)
    }

    while (started.load() < 2) {
        sleep(Duration.millisecond)
    }
    sleep(Duration.millisecond * 80)
    if (returnedMinWrap.load()) { return 1 }
    if (returnedMaxWrap.load()) { return 2 }
    return 0
}
