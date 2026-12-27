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

func testCpuProfileSampleEnvelopeAndHeapDump(): Int64 {
    let fds = LibC.malloc<Int32>(count: 2)
    if (unsafe { pipe(fds) } != 0i32) {
        unsafe { LibC.free(fds) }
        return fail("pipe setup for cpu profile")
    }
    let rFd = unsafe { fds.read(0) }
    let wFd = unsafe { fds.read(1) }
    unsafe { LibC.free(fds) }

    if (!diagStartCpuProfiling()) {
        let _ = sysClose(rFd); let _ = sysClose(wFd)
        return fail("diagStartCpuProfiling")
    }
    if (!diagRecordCpuSample(0x1111_2222u64, 101u64)) { return fail("record sample 0") }
    if (!diagRecordCpuSample(0x3333_4444u64, 202u64)) { return fail("record sample 1") }
    if (diagGetCpuSampleCount() != 2u64) { return fail("sample count == 2") }
    if (!diagStopCpuProfiling(wFd)) { return fail("diagStopCpuProfiling(wFd)") }
    if (!diagDumpHeap(wFd)) { return fail("diagDumpHeap(wFd)") }
    let _ = sysClose(wFd)

    // Expect: CPU profile (24B header + 8B count + 2*16B samples = 64B) + Heap dump (32B) = 96B
    let buf = LibC.malloc<UInt8>(count: 128)
    var got: UInt64 = 0u64
    while (got < 96u64) {
        let r = sysRead(rFd, unsafe { buf + Int64(got) }, 96u64 - got)
        if (r.isErr() || r.valU64() == 0u64) { break }
        got = got + r.valU64()
    }
    let _ = sysClose(rFd)
    let addr = UInt64(buf.toUIntNative())
    let magicOk = rawReadU8(addr) == 0x43u8 && rawReadU8(addr + 1u64) == 0x4Au8 &&
        rawReadU8(addr + 2u64) == 0x44u8 && rawReadU8(addr + 3u64) == 0x47u8 &&
        rawReadU8(addr + 5u64) == 2u8
    let cnt = rawReadU64(addr + 24u64)
    let pc0 = rawReadU64(addr + 32u64)
    let tid1 = rawReadU64(addr + 56u64)
    let heapKind = rawReadU8(addr + 64u64 + 5u64)
    unsafe { LibC.free(buf) }
    if (got != 96u64 || !magicOk || cnt != 2u64 || pc0 != 0x1111_2222u64 || tid1 != 202u64 || heapKind != 1u8) {
        return fail("cpu profile & heap dump envelope verification")
    }
    return 0
}

main(): Int64 {
    if (testDiagWriteAdvancesShortWrites() != 0) { return 1 }
    if (testConcurrentProfilingTransitions() != 0) { return 2 }
    if (testConcurrentBufferPublication() != 0) { return 3 }
    if (testCpuProfileSampleEnvelopeAndHeapDump() != 0) { return 4 }
    println("[PASS] rt_diag retry, atomic profiling, sample envelope, and buffer publication tests")
    return 0
}
