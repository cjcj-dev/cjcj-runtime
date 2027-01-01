// Host hardware queries with one signature per operation on every native target.

package rt_sys

// Processors available to this process, or 0 when the host cannot report them.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysCpuCount(): UInt32 {
    var mask = VArray<UInt64, $16>(repeat: 0u64)
    let addr = unsafe { Int64(CPointer<UInt8>(inout mask).toUIntNative()) }
    if (sysSyscall3(SYS_NR_SCHED_GETAFFINITY, 0, 128, addr).isErr()) { return 0u32 }
    var count = 0u32
    var i = 0i64
    while (i < 16i64) {
        var bits = mask[i]
        while (bits != 0u64) {
            bits = bits & (bits - 1u64)
            count += 1u32
        }
        i += 1i64
    }
    return count
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysCpuCount(): UInt32 { return sysDarwinCpuCount() }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysCpuCount(): UInt32 { return sysWinProcessorCount() }

// Linux `struct sysinfo`, 112 bytes: loads at words 1..3, totalram at word 4 and
// mem_unit in the low half of word 13.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sysinfo(info: CPointer<UInt64>): SysResult {
    return sysSyscall1(SYS_NR_SYSINFO, Int64(info.toUIntNative()))
}

// Installed memory in bytes, or 0 when the host cannot report it.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysPhysicalMemoryBytes(): UInt64 {
    var info = VArray<UInt64, $14>(repeat: 0u64)
    if (sysinfo(unsafe { CPointer<UInt64>(inout info) }).isErr()) { return 0u64 }
    return info[4] * (info[13] & 0xffff_ffffu64)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysPhysicalMemoryBytes(): UInt64 { return sysDarwinTotalMemoryBytes() }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysPhysicalMemoryBytes(): UInt64 { return sysWinTotalPhysMemBytes() }

// Writes up to three load averages and returns how many were written. Windows has
// no load average.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysLoadAverage(out: CPointer<Float64>, count: Int32): Int32 {
    var info = VArray<UInt64, $14>(repeat: 0u64)
    if (sysinfo(unsafe { CPointer<UInt64>(inout info) }).isErr()) { return 0i32 }
    let n = if (count > 3i32) { 3i32 } else { count }
    var i = 0i32
    while (i < n) {
        unsafe { out.write(Int64(i), Float64(info[Int64(i) + 1]) / 65536.0) }
        i += 1i32
    }
    return n
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysLoadAverage(out: CPointer<Float64>, count: Int32): Int32 {
    return sysDarwinLoadAvg(out, count)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysLoadAverage(_: CPointer<Float64>, _: Int32): Int32 { return 0i32 }

@When[os == "Linux" || env == "ohos"]
@FastNative
foreign func getauxval(kind: UInt64): UInt64
@When[os == "Linux" || env == "ohos"]
const AT_PAGESZ: UInt64 = 6u64

// Size of a virtual memory page, or 0 when the host cannot report it.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysHostPageSize(): UInt64 { return unsafe { getauxval(AT_PAGESZ) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysHostPageSize(): UInt64 { return sysDarwinPageSize() }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysHostPageSize(): UInt64 { return UInt64(sysWinPageSize()) }
