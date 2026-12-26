package rt_diag

import rt_mem.*
import rt_sys.*

foreign func pipe(fds: CPointer<Int32>): Int32

func fail(label: String): Int64 {
    eprintln("[FAIL] ${label}")
    return 1
}

func testDiagWriteAdvancesShortWrites(): Int64 {
    let fds = LibC.malloc<Int32>(count: 2)
    if (unsafe { pipe(fds) } != 0i32) {
        unsafe { LibC.free(fds) }
        return fail("pipe setup")
    }
    let readFd = unsafe { fds.read(0) }
    let writeFd = unsafe { fds.read(1) }

    let bytes = 1024u64 * 1024u64
    let data = LibC.malloc<UInt8>(count: Int64(bytes))
    var i: UInt64 = 0u64
    while (i < bytes) {
        let value = UInt8(i & 0xFFu64)
        unsafe { data.write(Int64(i), value) }
        i = i + 1u64
    }
    unsafe { LibC.free(fds) }
    let expected = 133693440u64

    let reader = spawn {
        var total: UInt64 = 0u64
        var checksum: UInt64 = 0u64
        let scratch = LibC.malloc<UInt8>(count: 8192)
        while (true) {
            let result = sysRead(readFd, scratch, 8192u64)
            if (result.isErr() || result.valU64() == 0u64) {
                break
            }
            let got = result.valU64()
            var j: UInt64 = 0u64
            while (j < got) {
                checksum = checksum + UInt64(unsafe { scratch.read(Int64(j)) })
                j = j + 1u64
            }
            total = total + got
        }
        unsafe { LibC.free(scratch) }
        let _ = sysClose(readFd)
        return if (total == bytes && checksum == expected) { 0u64 } else { 1u64 }
    }

    sysSchedYield()
    let writeOk = diagWrite(writeFd, UInt64(data.toUIntNative()), bytes)
    let _ = sysClose(writeFd)
    let readerStatus = reader.get()
    unsafe { LibC.free(data) }
    if (!writeOk || readerStatus != 0u64) {
        return fail("diagWrite short-write advancement")
    }
    return 0
}

func testConcurrentProfilingTransitions(): Int64 {
    if (diagIsCpuProfiling()) {
        return fail("profiling starts clear")
    }

    let workers = 8
    let rounds = 500
    let starts = LibC.malloc<UInt64>(count: 1)
    atomicStoreU64(starts, 0u64, MEMORY_ORDER_RELAXED)

    let jobs = Array<Future<UInt64>>(workers, { _ =>
        spawn {
            var round = 0
            while (round < rounds) {
                if (diagStartCpuProfiling()) {
                    let _ = atomicFetchAddU64(starts, 1u64)
                    sysSchedYield()
                    // A negative fd intentionally exercises the state transition
                    // without producing output; the CAS still must clear state.
                    let _ = diagStopCpuProfiling(-1i32)
                }
                sysSchedYield()
                round = round + 1
            }
            return 0u64
        }
    })
    for (job in jobs) {
        let _ = job.get()
    }

    if (diagIsCpuProfiling()) {
        let _ = diagStopCpuProfiling(-1i32)
        unsafe { LibC.free(starts) }
        return fail("profiling clears after contention")
    }
    let totalStarts = atomicLoadU64(starts, MEMORY_ORDER_ACQUIRE)
    unsafe { LibC.free(starts) }
    if (totalStarts == 0u64) {
        return fail("profiling contention made progress")
    }
    return 0
}

func testConcurrentBufferPublication(): Int64 {
    let workers = 8
    let jobs = Array<Future<UInt64>>(workers, { _ =>
        spawn {
            let _ = diagBuffer()
            return atomicLoadU64(g_diagBufferAddr, MEMORY_ORDER_ACQUIRE)
        }
    })
    var published = 0u64
    for (job in jobs) {
        let addr = job.get()
        if (addr == 0u64) {
            return fail("diagnostic buffer allocation")
        }
        if (published == 0u64) {
            published = addr
        } else if (published != addr) {
            return fail("diagnostic buffer publication is synchronized")
        }
    }
    return 0
}

main(): Int64 {
    if (testDiagWriteAdvancesShortWrites() != 0) { return 1 }
    if (testConcurrentProfilingTransitions() != 0) { return 2 }
    if (testConcurrentBufferPublication() != 0) { return 3 }
    println("[PASS] rt_diag retry, atomic profiling, and buffer publication tests")
    return 0
}
