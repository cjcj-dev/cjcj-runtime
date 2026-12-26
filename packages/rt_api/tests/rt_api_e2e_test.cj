// End-to-End L0 -> L1 -> L2 -> L3 -> L4 Integration Test for `cjcj-runtime`
//
// Exercises ALL native runtime layers together in one live process:
//   L0a `rt_asm`   -> `%fs:0` TLS base, RDTSC ticks, hardware lock-free atomics
//   L0b `rt_sys`   -> raw `SYS_mmap` ZGC heap @ `1 << 40..36`, `vmemCommitAnon`, clock, pid/tid
//   L1a `rt_mem`   -> `FutexMutex`, hardware atomics, raw memory ops
//   L1b `rt_obj`   -> 8B `StateWord`, 16B `MArray` header, 96B `TypeInfoRaw`, L14 `IsSuperReady`
//   L2  `rt_zgc`   -> `ZColorState`, 2 MiB `ZPage`, `ZPageTable`, 8 KiB progressive TLAB zeroing,
//                     `ZForwardingTable` relocation, load barrier self-healing, `ZStoreBarrierBuffer`
//   L3  `rt_sched` -> `HandshakeState` + `executeHandshakeAll`, `ProcessorRunQueue` + Chase-Lev steal
//   L4  `rt_api`   -> `ZRuntimeCallbacks` acyclic wiring + `CJCJ_MRT_*`/`CJCJ_MCC_*` entrypoints

package rt_api_e2e_test

import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_mem.{rawReadU64, rawWriteU64, rawWriteU8, rawMemSet}
import rt_obj.{
    ARRAY_LENGTH_OFFSET,
    TYPE_KIND_CLASS,
    TYPE_KIND_RAWARRAY,
    TypeInfoRaw,
    typeInfoPublishSuperBeforeUuid,
    typeInfoPublishUuidRelease,
    typeInfoIsSuperReady
}
import rt_api.*

var g_pass: Int64 = 0
var g_fail: Int64 = 0

func check(cond: Bool, label: String): Unit {
    if (cond) {
        g_pass = g_pass + 1
    } else {
        g_fail = g_fail + 1
        println("[FAIL] " + label)
    }
}

func makeTi(bufAddr: UInt64, slotIndex: UInt64, kind: Int8, instanceSize: UInt32): CPointer<TypeInfoRaw> {
    let stride = UInt64(sizeOf<TypeInfoRaw>())
    let tiPtr = unsafe { CPointer<TypeInfoRaw>(CPointer<UInt8>() + Int64(bufAddr + slotIndex * stride)) }
    var ti = TypeInfoRaw()
    ti.typeKind = kind
    ti.instanceOrComponentSize = instanceSize
    ti.align = 8u8
    unsafe { tiPtr.write(ti) }
    return tiPtr
}

func testBootAndCallbacks(): Unit {
    unsafe {
        // Pre-init fail-closed checks
        check(!rtApiIsInitialized(), "T1.pre: runtime starts uninitialized")
        check(rtApiNewObject(CPointer<TypeInfoRaw>(), 16u32) == 0u64, "T1.pre: NewObject fails closed before init")
        check(rtApiRequestMinorCycle() == 0u64, "T1.pre: InvokeGC fails closed before init")

        // Boot full L0->L4 stack (minimal OS/C-bootstrap cjstart boundary)
        check(CJCJ_MRT_CjRuntimeInit() == 0i32, "T1.boot: CJCJ_MRT_CjRuntimeInit returns 0")
        check(rtApiIsInitialized(), "T1.boot: runtime initialized")
        check(CJCJ_MRT_CjRuntimeInit() == -1i32, "T1.boot: duplicate init rejected")

        // L0 telemetry checks
        check(rtApiBootPid() > 0u64, "T1.L0: sysGetPid > 0")
        check(rtApiBootTid() > 0u64, "T1.L0: sysGetTid > 0")
        check(rtApiBootTlsBase() != 0u64, "T1.L0: %fs:0 TLS base non-zero")
        check(rtApiHeapBase() != 0u64 && (rtApiHeapBase() & (rtApiHeapBase() - 1u64)) == 0u64,
            "T1.L0/L2: ZGC heapBase is power-of-two virtual reservation")
        check(rtApiHeapSize() == RT_API_DEFAULT_HEAP_BYTES, "T1.L2: 4 MiB Eden+Survivor heap committed")

        // L4 acyclic ZRuntimeCallbacks gate check
        let cb = rtApiCallbacksPtr()
        check(zRuntimeCallbacksIsWired(cb), "T1.L4: ZRuntimeCallbacks wired at boot")
        // Verify fail-closed if callbacks are unwired temporarily, then re-wire
        zRuntimeCallbacksReset(cb)
        check(!zRuntimeCallbacksIsWired(cb), "T1.L4: unwired callbacks detected")
        check(rtApiRequestMinorCycle() == 0u64, "T1.L4: InvokeGC fails closed when ZRuntimeCallbacks unwired")
        check(zRuntimeCallbacksRegister(cb, 0x1001u64, 0x1002u64, 0x1003u64, 0x1004u64,
            UInt64(rtApiPollRegPtr().toUIntNative())), "T1.L4: re-register ZRuntimeCallbacks")
        check(zRuntimeCallbacksIsWired(cb), "T1.L4: ZRuntimeCallbacks wired again")
    }
}

func testAllocationHeadersAndTypeInfo(): Unit {
    let tiSlab = vmemCommitAnon(4096u64)
    check(tiSlab != 0u64, "T2.setup: TypeInfo slab allocated via rt_sys.vmemCommitAnon")

    unsafe {
        // Build Root -> Mid -> Leaf and Other class hierarchy (L14 IsSuperReady protocol)
        let tiRoot = makeTi(tiSlab, 0u64, TYPE_KIND_CLASS, 16u32)
        let tiMid = makeTi(tiSlab, 1u64, TYPE_KIND_CLASS, 24u32)
        let tiLeaf = makeTi(tiSlab, 2u64, TYPE_KIND_CLASS, 32u32)
        let tiOther = makeTi(tiSlab, 3u64, TYPE_KIND_CLASS, 16u32)
        let tiArr64 = makeTi(tiSlab, 4u64, TYPE_KIND_RAWARRAY, 8u32)

        check(typeInfoPublishUuidRelease(tiRoot, 101u32), "T3.L14: publish Root uuid")
        check(typeInfoPublishSuperBeforeUuid(tiMid, tiRoot), "T3.L14: publish Mid->Root before uuid")
        check(typeInfoPublishUuidRelease(tiMid, 102u32), "T3.L14: publish Mid uuid")
        check(typeInfoPublishSuperBeforeUuid(tiLeaf, tiMid), "T3.L14: publish Leaf->Mid before uuid")
        check(typeInfoPublishUuidRelease(tiLeaf, 103u32), "T3.L14: publish Leaf uuid")
        check(typeInfoPublishUuidRelease(tiOther, 104u32), "T3.L14: publish Other uuid")
        check(typeInfoPublishUuidRelease(tiArr64, 105u32), "T3.L14: publish Array64 uuid")

        // Immutability check after IsSuperReady
        check(typeInfoIsSuperReady(tiLeaf), "T3.L14: Leaf IsSuperReady true")
        check(!typeInfoPublishSuperBeforeUuid(tiLeaf, tiOther), "T3.L14: cannot mutate super after uuid publish")

        // Subtype queries through L4 Pure-Cangjie ABI rtApiIsSubType
        check(rtApiIsSubType(tiLeaf, tiRoot), "T3.L4: Leaf <: Root")
        check(rtApiIsSubType(tiLeaf, tiMid), "T3.L4: Leaf <: Mid")
        check(rtApiIsSubType(tiLeaf, tiLeaf), "T3.L4: Leaf <: Leaf")
        check(!rtApiIsSubType(tiLeaf, tiOther), "T3.L4: !(Leaf <: Other)")
        check(!rtApiIsSubType(tiRoot, tiLeaf), "T3.L4: !(Root <: Leaf)")

        // Allocate object & verify 8B StateWord header + zeroed payload
        let obj1 = rtApiNewObject(tiLeaf, 40u32)
        check(obj1 != 0u64 && obj1 >= rtApiHeapBase(), "T2.L2: obj1 allocated in ZGC heap")
        check(rtApiGetObjClass(obj1).toUIntNative() == tiLeaf.toUIntNative(), "T2.L1/L4: obj1 StateWord decodes tiLeaf")
        check(rawReadU64(obj1 + 8u64) == 0u64 && rawReadU64(obj1 + 32u64) == 0u64, "T2.L2: obj1 payload zeroed")

        // Allocate array & verify 16B MArray header (`StateWord@0`, `length@8`)
        let arr1 = rtApiNewArray(tiArr64, 10, 8u32)
        check(arr1 != 0u64, "T2.L2: arr1 allocated")
        check(rtApiGetObjClass(arr1).toUIntNative() == tiArr64.toUIntNative(), "T2.L1: arr1 header decodes tiArr64")
        check(rawReadU64(arr1 + UInt64(ARRAY_LENGTH_OFFSET)) == 10u64, "T2.L1: arr1 length == 10 at +8")

        // Overflow wraparound guard (`elemBytes=8, nElems=2^61+1` must reject!)
        let badArr = rtApiNewArray(tiArr64, 0x2000_0000_0000_0001, 8u32)
        check(badArr == 0u64, "T2.guard: overflow array allocation rejected")
        check(rtApiNewArray(tiArr64, -1, 8u32) == 0u64, "T2.guard: negative array length rejected")

        // Progressive 8 KiB TLAB zeroing across >64 KiB of allocations (triggers TLAB extension + refill!)
        let zeroedBefore = rtApiGetTlabZeroedBytes()
        var k: Int64 = 0
        while (k < 200) {
            let o = rtApiNewObject(tiRoot, 512u32)
            if (o == 0u64) {
                check(false, "T2.tlab: allocation failed during 100 KiB churn")
                break
            }
            k = k + 1
        }
        let zeroedAfter = rtApiGetTlabZeroedBytes()
        check(zeroedAfter > zeroedBefore, "T2.tlab: progressive 8 KiB zeroing advanced across churn")
        check(rtApiGetAllocatedHeapSize() >= 100u64 * 1024u64, "T2.stats: allocated heap size >= 100 KiB")

        // ---------------------------------------------------------------------
        // T4 & T5: ZGC Colored Ref Store, Relocation Forwarding, Handshake GC
        //          Flip, Load Barrier Remapping + CAS Self-Healing & Store Flush
        // ---------------------------------------------------------------------
        let holder = rtApiNewObject(tiMid, 32u32)
        let child = rtApiNewObject(tiLeaf, 40u32)
        check(holder != 0u64 && child != 0u64, "T4.setup: holder & child allocated")
        // Write a sentinel field inside `child` payload so we verify relocated copy integrity
        rawWriteU64(child + 16u64, 0xCAFE_BABE_1234_5678u64)

        let fieldSlot = holder + 8u64
        rtApiWriteRefField(fieldSlot, child)
        let rawColoredBefore = rawReadU64(fieldSlot)
        check(rawColoredBefore != 0u64 && rawColoredBefore != child, "T4.store: heap slot stores colored ZPointer")
        check(rtApiReadRefField(fieldSlot) == child, "T4.load: fast-path ReadRefField returns uncolored child")

        // Relocate `child` from Eden Page 0 -> Survivor Page 1 & publish forwarding entry
        let movedChild = rtApiRelocateEdenObject(child, 40u64)
        check(movedChild != 0u64 && movedChild != child, "T4.reloc: child relocated to Survivor Page 1")
        check(rtApiGetObjClass(movedChild).toUIntNative() == tiLeaf.toUIntNative(),
            "T4.reloc: relocated child preserved StateWord TypeInfo")
        check(rawReadU64(movedChild + 16u64) == 0xCAFE_BABE_1234_5678u64,
            "T4.reloc: relocated child preserved payload sentinel")

        // Trigger minor GC cycle -> flips young mark/relocate colors + runs L3 Handshake across all 4 mutators!
        let hsBefore = rtApiGetHandshakesCompleted()
        let gcNum1 = rtApiRequestMinorCycle()
        check(gcNum1 == 1u64 && rtApiGetGCCount() == 1u64, "T4.gc: minor cycle #1 completed")
        check(rtApiGetHandshakesCompleted() == hsBefore + RT_API_MAX_MUTATORS,
            "T4.L3: executeHandshakeAll ran closure on all 4 registered mutators")
        check(zRuntimeCallbacksInvocations(rtApiCallbacksPtr()) >= 1u64,
            "T4.L4: ZRuntimeCallbacks recorded handshake dispatch")

        // Now `fieldSlot` still holds the stale pre-flip colored pointer to `child`!
        // Reading via `rtApiReadRefField` MUST remap to `movedChild` AND self-heal `*fieldSlot`!
        let remapped = rtApiReadRefField(fieldSlot)
        check(remapped == movedChild, "T4.barrier: load barrier remapped stale Eden pointer -> Survivor movedChild")
        let rawColoredAfter = rawReadU64(fieldSlot)
        check(rawColoredAfter != rawColoredBefore, "T4.barrier: load barrier CAS self-healed heap slot in place")
        check(rtApiLoadBarrierPreloaded(rawColoredBefore, 0u64) == movedChild,
            "T4.barrier: preloaded slow-path barrier also resolves stale ZPointer -> movedChild")

        // T5: Store barrier buffering & `loadGood`-but-`storeBad` -> `storeGood` self-heal proof!
        let holder2 = rtApiNewObject(tiMid, 32u32)
        let slot2 = holder2 + 8u64
        rtApiWriteRefField(slot2, movedChild)
        check(rtApiIsSlotStoreGood(slot2), "T5.store: freshly written slot2 is storeGood")
        let _ = rtApiRequestMinorCycle() // flips young mark + relocate colors -> slot2 is now loadBad & storeBad
        // Load-barrier heals slot2 to `loadGood`, leaving it `storeBad`!
        check(rtApiReadRefField(slot2) == movedChild, "T5.store: ReadRefField heals slot2 to loadGood")
        check(!rtApiIsSlotStoreGood(slot2), "T5.store: load-healed slot2 is loadGood yet still storeBad")
        // Store barrier buffers slot2; flush MUST upgrade loadGood+storeBad -> storeGood via zBarrierSelfHealStoreGood!
        let flushesBefore = rtApiGetStoreBarrierFlushes()
        let _ = rtApiStoreBarrierOnHeapField(slot2)
        let drained = rtApiFlushStoreBarrierBuffer()
        check(drained >= 1u64 && rtApiGetStoreBarrierFlushes() > flushesBefore,
            "T5.store: StoreBarrierBuffer flushed loadGood+storeBad entry")
        check(rtApiIsSlotStoreGood(slot2),
            "T5.store: flush healed loadGood+storeBad slot2 all the way to storeGood")
        // Writing new target after flush works cleanly
        rtApiWriteRefField(slot2, obj1)
        check(rtApiReadRefField(slot2) == obj1, "T5.store: post-flush WriteRefField stores new target obj1")
        let gcNum3 = rtApiRequestMinorCycle()
        check(gcNum3 == 3u64, "T5.gc: minor cycle #3 completed")
    }

    let _ = vmemRelease(tiSlab, 4096u64)
}

func testSchedulerAndSafeRegions(): Unit {
    unsafe {
        // T6: L3 ProcessorRunQueue + Chase-Lev work-stealing + safe-region handshake transitions
        check(rtApiSpawnTask(0xA001u64, false), "T6.sched: spawn task 1")
        check(rtApiSpawnTask(0xA002u64, false), "T6.sched: spawn task 2")
        check(rtApiSpawnTask(0xA003u64, false), "T6.sched: spawn task 3")
        check(rtApiGetActiveTaskCount() == 3u64, "T6.sched: active task count == 3")

        // Thief steals oldest from Chase-Lev deque; owner pops local LIFO/next slot
        let stolen = rtApiStealTask()
        let local1 = rtApiPopLocalTask()
        let local2 = rtApiPopLocalTask()
        check(stolen != 0u64 && local1 != 0u64 && local2 != 0u64, "T6.sched: all 3 tasks retrieved via steal + local pop")
        check(stolen != local1 && local1 != local2 && stolen != local2, "T6.sched: no duplicate task retrieval")
        check(rtApiPopLocalTask() == 0u64 && rtApiStealTask() == 0u64, "T6.sched: run queue empty")
        check(rtApiGetActiveTaskCount() == 0u64, "T6.sched: active task count back to 0")

        // Concurrent owner spawn/pop vs 2 thief stealers verifying atomic CNT_ACTIVE_TASKS!
        let totalConcurrentTasks: Int64 = 120
        let fThief1 = spawn {
            var got: Int64 = 0
            var spins: Int64 = 0
            while (spins < 200000) {
                let t = rtApiStealTask()
                if (t != 0u64) {
                    got = got + 1
                }
                spins = spins + 1
            }
            return got
        }
        let fThief2 = spawn {
            var got: Int64 = 0
            var spins: Int64 = 0
            while (spins < 200000) {
                let t = rtApiStealTask()
                if (t != 0u64) {
                    got = got + 1
                }
                spins = spins + 1
            }
            return got
        }
        var ownerGot: Int64 = 0
        var idx: Int64 = 0
        while (idx < totalConcurrentTasks) {
            let _ = rtApiSpawnTask(0xB000u64 + UInt64(idx + 1), false)
            if ((idx & 1) == 1) {
                if (rtApiPopLocalTask() != 0u64) {
                    ownerGot = ownerGot + 1
                }
            }
            idx = idx + 1
        }
        while (true) {
            let rem = rtApiPopLocalTask()
            if (rem == 0u64) {
                break
            }
            ownerGot = ownerGot + 1
        }
        let t1Got = fThief1.get()
        let t2Got = fThief2.get()
        // Drain any remaining item if thieves finished early
        while (rtApiPopLocalTask() != 0u64) {
            ownerGot = ownerGot + 1
        }
        check(ownerGot + t1Got + t2Got == totalConcurrentTasks,
            "T6.sched.mt: concurrent spawn/pop/steal accounted for all 120 tasks")
        check(rtApiGetActiveTaskCount() == 0u64,
            "T6.sched.mt: atomic CNT_ACTIVE_TASKS exact 0 after concurrent drain")

        // Safe-region enter/leave + handshake completion
        check(rtApiEnterSafe(0u64), "T6.safe: mutator 0 enters saferegion")
        let hsBefore = rtApiGetHandshakesCompleted()
        let _ = rtApiRequestMinorCycle()
        check(rtApiGetHandshakesCompleted() == hsBefore + RT_API_MAX_MUTATORS,
            "T6.safe: handshake completes across saferegion mutator")
        check(rtApiLeaveSafe(0u64), "T6.safe: mutator 0 leaves saferegion")
        check(rtApiUptimeNanos() > 0u64, "T6.L0: monotonic uptime > 0 ns")
    }
}

func testShutdownAndReinit(): Unit {
    unsafe {
        check(CJCJ_MRT_CjRuntimeFini() == 0i32, "T7.fini: CJCJ_MRT_CjRuntimeFini returns 0")
        check(!rtApiIsInitialized(), "T7.fini: runtime marked uninitialized")
        check(CJCJ_MRT_CjRuntimeFini() == -1i32, "T7.fini: duplicate shutdown rejected")
        check(rtApiNewObject(CPointer<TypeInfoRaw>(), 16u32) == 0u64, "T7.fini: NewObject fails closed after shutdown")

        // Clean re-initialization cycle (proves zero leaked state across teardown)
        check(CJCJ_MRT_CjRuntimeInit() == 0i32, "T7.reinit: clean re-init succeeds")
        check(rtApiGetGCCount() == 0u64 && rtApiGetAllocatedHeapSize() == 0u64,
            "T7.reinit: telemetry cleanly zeroed on fresh init")
        check(CJCJ_MRT_CjRuntimeFini() == 0i32, "T7.reinit: final shutdown clean")
    }
}

func writeCStr(buf: UInt64, s: String): UInt64 {
    let bytes = s.toArray()
    var i: Int64 = 0
    while (i < bytes.size) {
        unsafe { (CPointer<UInt8>() + Int64(buf + UInt64(i))).write(bytes[i]) }
        i = i + 1
    }
    unsafe { (CPointer<UInt8>() + Int64(buf + UInt64(bytes.size))).write(0u8) }
    return buf
}

func readCStr(ptr: UInt64): String {
    if (ptr == 0u64) { return "" }
    let len = Int64(rtApiCStrLen(ptr))
    let arr = Array<UInt8>(len, repeat: 0u8)
    var i: Int64 = 0
    while (i < len) {
        arr[i] = unsafe { (CPointer<UInt8>() + Int64(ptr + UInt64(i))).read() }
        i = i + 1
    }
    return String.fromUtf8(arr)
}

func testCoreBaseOsAndLiveApi(): Unit {
    let page = rtApiMapPages(8192u64)
    check(page != 0u64, "T8.os: rtApiMapPages allocates 8 KiB")

    // OS syscalls & time
    check(rtApiOsGetPid() > 0i32, "T8.os: rtApiOsGetPid > 0")
    check(rtApiOsGetTid() > 0i32, "T8.os: rtApiOsGetTid > 0")
    let procs = rtApiOsInitProcessorCount()
    check(procs >= 1u32 && rtApiOsInitialProcessorCount() == procs, "T8.os: processor count >= 1")
    check(rtApiOsGetTotalRamBytes() >= 64u64 * 1024u64 * 1024u64, "T8.os: total RAM >= 64 MiB")
    let loadN = rtApiOsGetLoadAverage(page, 3i32)
    check(loadN == 3i32, "T8.os: load average returns 3 samples")

    let t0 = rtApiTimeMonoNanos()
    let _ = rtApiTimeSleepNano(2000000u64) // 2ms
    let t1 = rtApiTimeMonoNanos()
    check(t1 > t0, "T8.time: monotonic clock advances across rtApiTimeSleepNano")
    check(rtApiTimeMonoMicros() > 0u64 && rtApiTimeMonoMillis() > 0u64, "T8.time: micros/millis > 0")

    // MemUtils bounds-checked set/copy
    check(rtApiMemSet(page + 128u64, 64u64, 0x5Ai32, 32u64), "T8.mem: rtApiMemSet ok")
    check(!rtApiMemSet(page + 128u64, 16u64, 0x5Ai32, 32u64), "T8.mem: rtApiMemSet rejects overflow")
    check(rtApiMemCopy(page + 256u64, 64u64, page + 128u64, 32u64), "T8.mem: rtApiMemCopy ok")
    check(!rtApiMemCopy(page + 256u64, 16u64, page + 128u64, 32u64), "T8.mem: rtApiMemCopy rejects overflow")
    check(unsafe { (CPointer<UInt8>() + Int64(page + 256u64 + 31u64)).read() } == 0x5Au8, "T8.mem: copied byte matches")

    // Path::GetBaseName POSIX semantics
    let pBuf = page + 512u64
    let oBuf = page + 768u64
    let _ = writeCStr(pBuf, "/usr/local/lib/libcangjie-runtime.so///")
    let bLen = rtApiOsPathBaseName(pBuf, oBuf, 256u64)
    check(bLen == 21 && readCStr(oBuf) == "libcangjie-runtime.so", "T8.path: basename strips dir & trailing slashes")
    let _ = writeCStr(pBuf, "///")
    let _ = rtApiOsPathBaseName(pBuf, oBuf, 256u64)
    check(readCStr(oBuf) == "/", "T8.path: basename of '///' is '/'")

    // CString env & string parsers
    let _ = writeCStr(pBuf, " 128 MB ")
    check(rtApiParseSizeFromEnv(pBuf) == 128u64 * 1024u64, "T8.env: ParseSizeFromEnv(' 128 MB ') == 131072 KB")
    let _ = writeCStr(pBuf, " 250 ms ")
    check(rtApiParseTimeFromEnv(pBuf) == 250000000u64, "T8.env: ParseTimeFromEnv(' 250 ms ') == 250e6 ns")
    let _ = writeCStr(pBuf, "2s")
    check(rtApiParseTimeFromEnv(pBuf) == 2000000000u64, "T8.env: ParseTimeFromEnv('2s') == 2e9 ns")
    let _ = writeCStr(pBuf, " -42 ")
    check(rtApiParseNumFromEnv(pBuf) == -42i32, "T8.env: ParseNumFromEnv(' -42 ') == -42")
    let _ = writeCStr(pBuf, "99")
    check(rtApiParsePosNumFromEnv(pBuf) == 99u64, "T8.env: ParsePosNumFromEnv('99') == 99")
    let _ = writeCStr(pBuf, "TRUE")
    check(rtApiParseFlagFromEnv(pBuf), "T8.env: ParseFlagFromEnv('TRUE') == true")
    let _ = writeCStr(pBuf, "false")
    check(!rtApiParseFlagFromEnv(pBuf), "T8.env: ParseFlagFromEnv('false') == false")

    // Log level, command injection, pretty formatters & log file state
    let _ = writeCStr(pBuf, " d ")
    check(rtApiParseLogLevel(pBuf) == RTLOG_LEVEL_DEBUG, "T8.log: ParseLogLevel(' d ') == DEBUG")
    let _ = writeCStr(pBuf, "bad")
    check(rtApiParseLogLevel(pBuf) == -1i32, "T8.log: ParseLogLevel('bad') == -1")
    let _ = writeCStr(pBuf, "/tmp/safe.log")
    check(!rtApiHasCommandInjection(pBuf), "T8.log: safe path has no injection")
    let _ = writeCStr(pBuf, "/tmp/bad;rm")
    check(rtApiHasCommandInjection(pBuf), "T8.log: semicolon detected as injection")

    let _ = rtApiFormatPrettyU64(12345678u64, oBuf, 64u64)
    check(readCStr(oBuf) == "12,345,678", "T8.log: Pretty(12345678) == '12,345,678'")
    let _ = writeCStr(pBuf, "B")
    let _ = rtApiFormatPrettyOrderInfo(4096u64, pBuf, oBuf, 64u64)
    check(readCStr(oBuf) == "4KiB", "T8.log: PrettyOrderInfo(4096, 'B') == '4KiB'")
    let _ = writeCStr(pBuf, "s")
    let _ = rtApiFormatPrettyOrderMathNano(5000000u64, pBuf, oBuf, 64u64)
    check(readCStr(oBuf) == "5ms", "T8.log: PrettyOrderMathNano(5e6, 's') == '5ms'")

    let _ = rtApiLogFileSetEnabled(LOG_TYPE_CJTHREAD_IDX, true)
    check(rtApiLogFileIsEnabled(LOG_TYPE_CJTHREAD_IDX), "T8.log: LogFile enable state round-trip")
    let _ = rtApiLogFileSetEnabled(LOG_TYPE_CJTHREAD_IDX, false)
    check(!rtApiLogFileIsEnabled(LOG_TYPE_CJTHREAD_IDX), "T8.log: LogFile disable state round-trip")

    // Command-line args deep copy & retrieval
    let s0 = writeCStr(page + 1024u64, "prog")
    let s1 = writeCStr(page + 1088u64, "--flag=val")
    let argvArr = page + 1280u64
    rawWriteU64(argvArr, s0)
    rawWriteU64(argvArr + 8u64, s1)
    check(rtApiCmdArgsSet(2i32, argvArr) == RT_E_OK, "T8.args: rtApiCmdArgsSet stores 2 args")
    check(rtApiCmdArgsCount() == 2i32, "T8.args: rtApiCmdArgsCount == 2")
    let storedArgv = rtApiCmdArgsGet()
    check(storedArgv != 0u64, "T8.args: rtApiCmdArgsGet non-null")
    // Overwrite source memory to prove deep copy!
    let _ = writeCStr(page + 1024u64, "XXXX")
    check(readCStr(rawReadU64(storedArgv)) == "prog", "T8.args: argv[0] deep-copied")
    check(readCStr(rawReadU64(storedArgv + 8u64)) == "--flag=val", "T8.args: argv[1] deep-copied")
    check(rawReadU64(storedArgv + 16u64) == 0u64, "T8.args: argv[2] NULL terminator")

    // R2G: every rejected deep-copy input must leave the previously saved argv untouched.
    let preservedArgv = rtApiCmdArgsGet()
    let preservedCount = rtApiCmdArgsCount()
    check(rtApiCmdArgsSet(Int32(RT_API_CMD_ARGS_MAX + 1u64), argvArr) == RT_E_ARGS,
        "R2G.args: oversized argc rejected before allocation")
    check(rtApiCmdArgsGet() == preservedArgv && rtApiCmdArgsCount() == preservedCount &&
        readCStr(rawReadU64(preservedArgv)) == "prog",
        "R2G.args: oversized argc preserves saved argv")

    let longPage = vmemCommitAnon(2u64 * 1024u64 * 1024u64)
    let longArgv = longPage
    let longStr = longPage + 4096u64
    rawMemSet(longStr, 65u8, RT_API_CMD_ARG_MAX_BYTES + 1u64)
    rawWriteU64(longArgv, longStr)
    check(rtApiCmdArgsSet(1i32, longArgv) == RT_E_ARGS,
        "R2G.args: unterminated string beyond per-arg limit rejected")
    check(rtApiCmdArgsGet() == preservedArgv && rtApiCmdArgsCount() == preservedCount,
        "R2G.args: unterminated string preserves saved argv")
    rawWriteU8(longStr + RT_API_CMD_ARG_MAX_BYTES + 1u64, 0u8)
    check(rtApiCmdArgsSet(1i32, longArgv) == RT_E_ARGS,
        "R2G.args: oversized terminated string rejected")
    check(rtApiCmdArgsGet() == preservedArgv && rtApiCmdArgsCount() == preservedCount,
        "R2G.args: oversized string preserves saved argv")
    let _ = vmemRelease(longPage, 2u64 * 1024u64 * 1024u64)

    let totalPage = vmemCommitAnon(2u64 * 1024u64 * 1024u64)
    let totalArgv = totalPage
    let totalStr = totalPage + 262144u64
    let totalArgc: Int32 = 16384i32
    rawMemSet(totalStr, 66u8, 1024u64)
    rawWriteU8(totalStr + 1024u64, 0u8)
    var totalI: UInt64 = 0u64
    while (totalI < UInt64(totalArgc)) {
        rawWriteU64(totalArgv + totalI * 8u64, totalStr)
        totalI = totalI + 1u64
    }
    check(rtApiCmdArgsSet(totalArgc, totalArgv) == RT_E_ARGS,
        "R2G.args: total allocation byte limit rejected")
    check(rtApiCmdArgsGet() == preservedArgv && rtApiCmdArgsCount() == preservedCount &&
        readCStr(rawReadU64(preservedArgv + 8u64)) == "--flag=val",
        "R2G.args: total byte rejection preserves saved argv")
    let _ = vmemRelease(totalPage, 2u64 * 1024u64 * 1024u64)

    let _ = rtApiCmdArgsFree()
    check(rtApiCmdArgsGet() == 0u64 && rtApiCmdArgsCount() == 0i32, "T8.args: freed cleanly")

    // Task handle pool alloc -> concurrent complete -> timed wait -> release
    let slot = rtApiTaskSlotAlloc(0x1111u64, 0x2222u64)
    check(slot != 0u64 && rtApiTaskSlotGetFn(slot) == 0x1111u64 && rtApiTaskSlotGetArg(slot) == 0x2222u64,
        "T8.task: task slot allocated with fn & arg")
    let outRetPtr = page + 1536u64
    rawWriteU64(outRetPtr, 0u64)
    check(rtApiLiveGetTaskRetWithTimeout(slot, outRetPtr, 2000000) == RT_E_TIMEOUT,
        "T8.task: GetTaskRetWithTimeout times out before completion")
    let fComp = spawn {
        let _ = rtApiTimeSleepNano(3000000u64)
        let _ = rtApiTaskSlotComplete(slot, 0xDEAD_BEEFu64)
        return 0
    }
    check(rtApiLiveGetTaskRetWithTimeout(slot, outRetPtr, 500000000) == RT_E_OK,
        "T8.task: GetTaskRetWithTimeout wakes on concurrent completion")
    check(rawReadU64(outRetPtr) == 0xDEAD_BEEFu64, "T8.task: result pointer matches 0xDEAD_BEEF")
    let _ = fComp.get()
    let _ = rtApiLiveReleaseHandle(slot)
    check(rtApiLiveGetTaskRet(slot, outRetPtr) == RT_E_ARGS, "T8.task: released handle rejected")

    // GCThreshold live state
    let _ = rtApiLiveSetGCThreshold(64u64)
    check(rtApiLiveGetGCThresholdBytes() == 64u64 * 1024u64, "T8.gc: SetGCThreshold stores KB*1024")

    check(rtApiUnmapPages(page, 8192u64), "T8.os: rtApiUnmapPages unmaps cleanly")
}

func testSignalAndMutatorState() {
    let page = rtApiMapPages(8192u64)
    check(page != 0u64, "W17: scratch page mapped")

    // Signal routing covers every Linux signal number
    var n: Int32 = 1i32
    var routes = true
    while (n <= 64i32) {
        let want = if (n == 13i32 || n == 25i32) {
            RT_SIG_ROUTE_CHAIN
        } else if (n == 4i32 || n == 5i32 || n == 6i32 || n == 7i32 || n == 8i32 || n == 11i32) {
            RT_SIG_ROUTE_PLATFORM
        } else {
            RT_SIG_ROUTE_NOTIFY
        }
        routes = routes && rtSigRoute(n) == want
        n = n + 1i32
    }
    check(routes, "W17.sig: route of signals 1..64")

    // Invalid signal/pointer inputs fail closed before any signal-table access.
    check(rtSigPendingAdd(0u64, 10i32) == 0u64 && rtSigPendingAdd(page, 0i32) == 0u64 &&
        rtSigPendingAdd(page, -1i32) == 0u64 && rtSigPendingAdd(page, 66i32) == 0u64,
        "W17.sig: pending add rejects null table and out-of-range signals")
    check(rtSigPendingTake(0u64, 64i32) == -1i32 && rtSigPendingTake(page, 0i32) == -1i32 &&
        rtSigPendingTake(page, -1i32) == -1i32 && rtSigPendingTake(page, 66i32) == -1i32,
        "W17.sig: pending take rejects null table and oversized last")
    check(rtSigPendingTake(page, 65i32) == -1i32, "W17.sig: empty table takes nothing")
    let _ = rtSigPendingAdd(page, 65i32)
    let _ = rtSigPendingAdd(page, 12i32)
    let _ = rtSigPendingAdd(page, 12i32)
    let _ = rtSigPendingAdd(page, 10i32)
    check(rtSigPendingTake(page, 65i32) == 10i32 && rtSigPendingTake(page, 65i32) == 12i32 &&
        rtSigPendingTake(page, 65i32) == 12i32 && rtSigPendingTake(page, 65i32) == 65i32 &&
        rtSigPendingTake(page, 65i32) == -1i32, "W17.sig: takes 10, 12, 12, 65, none")

    // Mask filtering: marked signals leave the set, others stay (stride 24, marks 11, 64)
    let marks = page + 1024u64
    let set = page + 512u64
    rawWriteU8(marks + 11u64 * 24u64, 1u8)
    rawWriteU8(marks + 64u64 * 24u64, 1u8)
    rawWriteU64(set, 0xFFFF_FFFF_FFFF_FFFFu64)
    rawWriteU64(set + 8u64, 0x55u64)
    let _ = rtSigMaskDropMarked(set, marks, 24u64, 65i32)
    check(rawReadU64(set) == 0x7FFF_FFFF_FFFF_FBFFu64 && rawReadU64(set + 8u64) == 0x55u64,
        "W17.sig: mask drops exactly signals 11 and 64")
    check(rtSigMaskDropMarked(0u64, marks, 24u64, 65i32) == 0u64 &&
        rtSigMaskDropMarked(set, 0u64, 24u64, 65i32) == 0u64 &&
        rtSigMaskDropMarked(set, marks, 0u64, 65i32) == 0u64 &&
        rtSigMaskDropMarked(set, marks, 24u64, 1025i32) == 0u64,
        "W17.sig: mask drop rejects null pointers and oversized nsig")

    // Chained handler plan
    rawWriteU64(set, 0u64)
    check(rtSigChainPlan(0u64, 0u32, 10i32, set) == RT_SIG_CHAIN_NONE &&
        rtSigChainPlan(1u64, 0u32, 10i32, set) == RT_SIG_CHAIN_IGNORED && rawReadU64(set) == 0u64,
        "W17.sig: SIG_DFL and SIG_IGN are not called and leave the mask alone")
    check(rtSigChainPlan(0x1000u64, 0x4000_0004u32, 10i32, set) == (RT_SIG_CHAIN_CALL | RT_SIG_CHAIN_SIGINFO) &&
        rawReadU64(set) == 0u64, "W17.sig: SA_NODEFER keeps the mask")
    check(rtSigChainPlan(0x1000u64, 0x8000_0000u32, 10i32, set) == (RT_SIG_CHAIN_CALL | RT_SIG_CHAIN_RESET) &&
        rawReadU64(set) == 0x200u64, "W17.sig: signal joins the mask, SA_RESETHAND reported")
    check(rtSigChainPlan(0x1000u64, 0u32, 0i32, set) == RT_SIG_CHAIN_NONE &&
        rtSigChainPlan(0x1000u64, 0u32, -1i32, set) == RT_SIG_CHAIN_NONE &&
        rtSigChainPlan(0x1000u64, 0u32, RT_SIG_NSIG, set) == RT_SIG_CHAIN_NONE &&
        rtSigChainPlan(0x1000u64, 0u32, 10i32, 0u64) == RT_SIG_CHAIN_NONE,
        "W17.sig: chain plan rejects invalid signals and null mask")

    // Handler lookup by function pointer (16-byte entries)
    let tab = page + 4096u64
    rawWriteU64(tab, 0xA0u64)
    rawWriteU64(tab + 16u64, 0xB0u64)
    rawWriteU64(tab + 32u64, 0xB0u64)
    check(rtSigHandlerFind(tab, 3u64, 16u64, 0xB0u64) == 1i64 && rtSigHandlerFind(tab, 3u64, 16u64, 0xC0u64) == -1i64 &&
        rtSigHandlerFind(tab, 0u64, 16u64, 0xA0u64) == -1i64, "W17.sig: first match, miss and empty table")
    check(rtSigHandlerFind(0u64, 1u64, 16u64, 0xA0u64) == -1i64 &&
        rtSigHandlerFind(tab, 1u64, 0u64, 0xA0u64) == -1i64,
        "W17.sig: handler lookup rejects null entries and zero stride")

    // si_code name ids
    check(rtSigCodeNameId(11i32, 0i32) == 0i32 && rtSigCodeNameId(11i32, 128i32) == 1i32 &&
        rtSigCodeNameId(6i32, -6i32) == 7i32 && rtSigCodeNameId(6i32, -7i32) == 37i32, "W17.sig: generic si_code ids")
    check(rtSigCodeNameId(11i32, 1i32) == 8i32 && rtSigCodeNameId(11i32, 9i32) == 12i32 &&
        rtSigCodeNameId(7i32, 5i32) == 17i32 && rtSigCodeNameId(7i32, 6i32) == 18i32 &&
        rtSigCodeNameId(4i32, 8i32) == 26i32 && rtSigCodeNameId(4i32, 9i32) == 27i32 &&
        rtSigCodeNameId(8i32, 1i32) == 28i32 && rtSigCodeNameId(8i32, 14i32) == 36i32 &&
        rtSigCodeNameId(13i32, 1i32) == 38i32, "W17.sig: per-signal si_code ids")

    // Saferegion state and leave publication
    let sr = page + 256u64
    let hs = page + 264u64
    let _ = rtMutSetSaferegion(sr, RT_MUT_SAFE_TRUE)
    rawWriteU64(hs, 1u64)
    check(rtMutInSaferegion(sr) && rawReadU64(sr) == 0x17161514u64, "W17.mut: enter publishes the safe state")
    let _ = rtMutPublishLeave(hs, sr)
    check(!rtMutInSaferegion(sr) && rawReadU64(sr) == 0x03020100u64 && rawReadU64(hs) == 0u64,
        "W17.mut: leave clears both state words")

    // Suspension requests
    let fl = page + 272u64
    let _ = rtMutSuspendSet(fl, 2u32)
    let _ = rtMutSuspendSet(fl, 4u32)
    check(rtMutSuspendLoad(fl) == 6u32 && rtMutSuspendAction(6u32, true) == RT_MUT_ACT_SYNC, "W17.mut: sync wins")
    let _ = rtMutSuspendClear(fl, 2u32)
    check(rtMutSuspendLoad(fl) == 4u32 && rtMutSuspendAction(4u32, true) == RT_MUT_ACT_PREEMPT &&
        rtMutSuspendAction(4u32, false) == RT_MUT_ACT_EXIT && rtMutSuspendAction(0u32, false) == RT_MUT_ACT_NONE,
        "W17.mut: then preempt, exit, none")
    check(rtMutParkNext(true, true) == 1i32 && rtMutParkNext(false, true) == 2i32 && rtMutParkNext(false, false) == 3i32,
        "W17.mut: park preparation")
    check(rtMutWatermarkNeedsPoll(false, 0u64, 0u64, 1u64) && !rtMutWatermarkNeedsPoll(true, 0u64, 64u64, 1u64) &&
        rtMutWatermarkNeedsPoll(true, 32u64, 64u64, 1u64) && !rtMutWatermarkNeedsPoll(true, 64u64, 64u64, 1u64) &&
        !rtMutWatermarkNeedsPoll(true, 32u64, 65u64, 1u64), "W17.mut: watermark poll")
    let _ = rtMutEnumYoungSet(page + 280u64, true)
    let youngOn = rtMutEnumYoungGet(page + 280u64)
    let _ = rtMutEnumYoungSet(page + 280u64, false)
    check(youngOn && !rtMutEnumYoungGet(page + 280u64), "W17.mut: enum-young flag")

    // Concurrent set/clear on one flag word loses no update
    let word = page + 288u64
    let futures = Array<Future<Unit>>(4, {t => spawn {
        let bit = 1u32 << UInt32(t)
        for (_ in 0..20000) {
            let _ = rtMutSuspendSet(word, bit)
            let _ = rtMutSuspendClear(word, bit)
        }
        let _ = rtMutSuspendSet(word, bit)
    }})
    for (f in futures) { f.get() }
    check(rtMutSuspendLoad(word) == 15u32, "W17.mut: concurrent flag updates")

    // Management readers: overflow count, any slot, none (64-byte slots)
    let slots = page + 4096u64 + 1024u64
    let ov = page + 296u64
    check(!rtMgrReadersActive(ov, slots, 16u64, 64u64), "W17.mgr: no reader")
    rawWriteU64(slots + 15u64 * 64u64, 0x1234u64)
    check(rtMgrReadersActive(ov, slots, 16u64, 64u64) && !rtMgrReadersActive(ov, slots, 15u64, 64u64),
        "W17.mgr: last slot is seen, scan stays in bounds")
    rawWriteU64(slots + 15u64 * 64u64, 0u64)
    rawWriteU64(ov, 1u64)
    check(rtMgrReadersActive(ov, slots, 16u64, 64u64), "W17.mgr: overflow reader")
    let tls = 0x7F12_3456_7840u64
    check(rtMgrReaderSlot(tls, 127u64) == (((tls >> 6) ^ (tls >> 12) ^ (tls >> 22)) % 128u64), "W17.mgr: slot index")
    check(rtApiUnmapPages(page, 8192u64), "W17: scratch page unmapped")
}

main(): Int64 {
    testBootAndCallbacks()
    testAllocationHeadersAndTypeInfo()
    testSchedulerAndSafeRegions()
    testShutdownAndReinit()
    testCoreBaseOsAndLiveApi()
    testSignalAndMutatorState()

    println("[rt_api_e2e_test] passed=${g_pass} failed=${g_fail}")
    if (g_fail != 0) {
        return 1
    }
    return 0
}
