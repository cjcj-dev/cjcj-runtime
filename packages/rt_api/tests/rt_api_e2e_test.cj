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
import rt_mem.{rawReadU64, rawWriteU64}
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
        check(CJCJ_MCC_NewObject(CPointer<TypeInfoRaw>(), 16u32) == 0u64, "T1.pre: NewObject fails closed before init")
        check(CJCJ_MCC_InvokeGC() == 0u64, "T1.pre: InvokeGC fails closed before init")

        // Boot full L0->L4 stack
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
        check(CJCJ_MCC_InvokeGC() == 0u64, "T1.L4: InvokeGC fails closed when ZRuntimeCallbacks unwired")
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

        // Subtype queries through L4 CJCJ_MCC_IsSubType
        check(CJCJ_MCC_IsSubType(tiLeaf, tiRoot), "T3.L4: Leaf <: Root")
        check(CJCJ_MCC_IsSubType(tiLeaf, tiMid), "T3.L4: Leaf <: Mid")
        check(CJCJ_MCC_IsSubType(tiLeaf, tiLeaf), "T3.L4: Leaf <: Leaf")
        check(!CJCJ_MCC_IsSubType(tiLeaf, tiOther), "T3.L4: !(Leaf <: Other)")
        check(!CJCJ_MCC_IsSubType(tiRoot, tiLeaf), "T3.L4: !(Root <: Leaf)")

        // Allocate object & verify 8B StateWord header + zeroed payload
        let obj1 = CJCJ_MCC_NewObject(tiLeaf, 40u32)
        check(obj1 != 0u64 && obj1 >= rtApiHeapBase(), "T2.L2: obj1 allocated in ZGC heap")
        check(CJCJ_MCC_GetObjClass(obj1).toUIntNative() == tiLeaf.toUIntNative(), "T2.L1/L4: obj1 StateWord decodes tiLeaf")
        check(rawReadU64(obj1 + 8u64) == 0u64 && rawReadU64(obj1 + 32u64) == 0u64, "T2.L2: obj1 payload zeroed")

        // Allocate array & verify 16B MArray header (`StateWord@0`, `length@8`)
        let arr1 = CJCJ_MCC_NewArray(tiArr64, 10, 8u32)
        check(arr1 != 0u64, "T2.L2: arr1 allocated")
        check(CJCJ_MCC_GetObjClass(arr1).toUIntNative() == tiArr64.toUIntNative(), "T2.L1: arr1 header decodes tiArr64")
        check(rawReadU64(arr1 + UInt64(ARRAY_LENGTH_OFFSET)) == 10u64, "T2.L1: arr1 length == 10 at +8")

        // Overflow wraparound guard (`elemBytes=8, nElems=2^61+1` must reject!)
        let badArr = CJCJ_MCC_NewArray(tiArr64, 0x2000_0000_0000_0001, 8u32)
        check(badArr == 0u64, "T2.guard: overflow array allocation rejected")
        check(CJCJ_MCC_NewArray(tiArr64, -1, 8u32) == 0u64, "T2.guard: negative array length rejected")

        // Progressive 8 KiB TLAB zeroing across >64 KiB of allocations (triggers TLAB extension + refill!)
        let zeroedBefore = rtApiGetTlabZeroedBytes()
        var k: Int64 = 0
        while (k < 200) {
            let o = CJCJ_MCC_NewObject(tiRoot, 512u32)
            if (o == 0u64) {
                check(false, "T2.tlab: allocation failed during 100 KiB churn")
                break
            }
            k = k + 1
        }
        let zeroedAfter = rtApiGetTlabZeroedBytes()
        check(zeroedAfter > zeroedBefore, "T2.tlab: progressive 8 KiB zeroing advanced across churn")
        check(CJCJ_MCC_GetAllocatedHeapSize() >= 100u64 * 1024u64, "T2.stats: allocated heap size >= 100 KiB")

        // ---------------------------------------------------------------------
        // T4 & T5: ZGC Colored Ref Store, Relocation Forwarding, Handshake GC
        //          Flip, Load Barrier Remapping + CAS Self-Healing & Store Flush
        // ---------------------------------------------------------------------
        let holder = CJCJ_MCC_NewObject(tiMid, 32u32)
        let child = CJCJ_MCC_NewObject(tiLeaf, 40u32)
        check(holder != 0u64 && child != 0u64, "T4.setup: holder & child allocated")
        // Write a sentinel field inside `child` payload so we verify relocated copy integrity
        rawWriteU64(child + 16u64, 0xCAFE_BABE_1234_5678u64)

        let fieldSlot = holder + 8u64
        CJCJ_MCC_WriteRefField(fieldSlot, child)
        let rawColoredBefore = rawReadU64(fieldSlot)
        check(rawColoredBefore != 0u64 && rawColoredBefore != child, "T4.store: heap slot stores colored ZPointer")
        check(CJCJ_MCC_ReadRefField(fieldSlot) == child, "T4.load: fast-path ReadRefField returns uncolored child")

        // Relocate `child` from Eden Page 0 -> Survivor Page 1 & publish forwarding entry
        let movedChild = rtApiRelocateEdenObject(child, 40u64)
        check(movedChild != 0u64 && movedChild != child, "T4.reloc: child relocated to Survivor Page 1")
        check(CJCJ_MCC_GetObjClass(movedChild).toUIntNative() == tiLeaf.toUIntNative(),
            "T4.reloc: relocated child preserved StateWord TypeInfo")
        check(rawReadU64(movedChild + 16u64) == 0xCAFE_BABE_1234_5678u64,
            "T4.reloc: relocated child preserved payload sentinel")

        // Trigger minor GC cycle -> flips young mark/relocate colors + runs L3 Handshake across all 4 mutators!
        let hsBefore = rtApiGetHandshakesCompleted()
        let gcNum1 = CJCJ_MCC_InvokeGC()
        check(gcNum1 == 1u64 && CJCJ_MCC_GetGCCount() == 1u64, "T4.gc: minor cycle #1 completed")
        check(rtApiGetHandshakesCompleted() == hsBefore + RT_API_MAX_MUTATORS,
            "T4.L3: executeHandshakeAll ran closure on all 4 registered mutators")
        check(zRuntimeCallbacksInvocations(rtApiCallbacksPtr()) >= 1u64,
            "T4.L4: ZRuntimeCallbacks recorded handshake dispatch")

        // Now `fieldSlot` still holds the stale pre-flip colored pointer to `child`!
        // Reading via `CJCJ_MCC_ReadRefField` MUST remap to `movedChild` AND self-heal `*fieldSlot`!
        let remapped = CJCJ_MCC_ReadRefField(fieldSlot)
        check(remapped == movedChild, "T4.barrier: load barrier remapped stale Eden pointer -> Survivor movedChild")
        let rawColoredAfter = rawReadU64(fieldSlot)
        check(rawColoredAfter != rawColoredBefore, "T4.barrier: load barrier CAS self-healed heap slot in place")
        check(CJCJ_MCC_LoadBarrierOnOopFieldPreloaded(rawColoredBefore, 0u64) == movedChild,
            "T4.barrier: preloaded slow-path barrier also resolves stale ZPointer -> movedChild")

        // T5: Store barrier buffering & `loadGood`-but-`storeBad` -> `storeGood` self-heal proof!
        let holder2 = CJCJ_MCC_NewObject(tiMid, 32u32)
        let slot2 = holder2 + 8u64
        CJCJ_MCC_WriteRefField(slot2, movedChild)
        check(rtApiIsSlotStoreGood(slot2), "T5.store: freshly written slot2 is storeGood")
        let _ = CJCJ_MCC_InvokeGC() // flips young mark + relocate colors -> slot2 is now loadBad & storeBad
        // Load-barrier heals slot2 to `loadGood`, leaving it `storeBad`!
        check(CJCJ_MCC_ReadRefField(slot2) == movedChild, "T5.store: ReadRefField heals slot2 to loadGood")
        check(!rtApiIsSlotStoreGood(slot2), "T5.store: load-healed slot2 is loadGood yet still storeBad")
        // Store barrier buffers slot2; flush MUST upgrade loadGood+storeBad -> storeGood via zBarrierSelfHealStoreGood!
        let flushesBefore = rtApiGetStoreBarrierFlushes()
        CJCJ_MCC_StoreBarrierOnHeapField(slot2)
        let drained = rtApiFlushStoreBarrierBuffer()
        check(drained >= 1u64 && rtApiGetStoreBarrierFlushes() > flushesBefore,
            "T5.store: StoreBarrierBuffer flushed loadGood+storeBad entry")
        check(rtApiIsSlotStoreGood(slot2),
            "T5.store: flush healed loadGood+storeBad slot2 all the way to storeGood")
        // Writing new target after flush works cleanly
        CJCJ_MCC_WriteRefField(slot2, obj1)
        check(CJCJ_MCC_ReadRefField(slot2) == obj1, "T5.store: post-flush WriteRefField stores new target obj1")
        let gcNum3 = CJCJ_MCC_InvokeGC()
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
        check(CJCJ_MCC_GetCJThreadNumber() == 3u64, "T6.sched: active task count == 3")

        // Thief steals oldest from Chase-Lev deque; owner pops local LIFO/next slot
        let stolen = rtApiStealTask()
        let local1 = rtApiPopLocalTask()
        let local2 = rtApiPopLocalTask()
        check(stolen != 0u64 && local1 != 0u64 && local2 != 0u64, "T6.sched: all 3 tasks retrieved via steal + local pop")
        check(stolen != local1 && local1 != local2 && stolen != local2, "T6.sched: no duplicate task retrieval")
        check(rtApiPopLocalTask() == 0u64 && rtApiStealTask() == 0u64, "T6.sched: run queue empty")
        check(CJCJ_MCC_GetCJThreadNumber() == 0u64, "T6.sched: active task count back to 0")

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
        check(CJCJ_MCC_GetCJThreadNumber() == 0u64,
            "T6.sched.mt: atomic CNT_ACTIVE_TASKS exact 0 after concurrent drain")

        // Safe-region enter/leave + handshake completion
        check(rtApiEnterSafe(0u64), "T6.safe: mutator 0 enters saferegion")
        let hsBefore = rtApiGetHandshakesCompleted()
        let _ = CJCJ_MCC_InvokeGC()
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
        check(CJCJ_MCC_NewObject(CPointer<TypeInfoRaw>(), 16u32) == 0u64, "T7.fini: NewObject fails closed after shutdown")

        // Clean re-initialization cycle (proves zero leaked state across teardown)
        check(CJCJ_MRT_CjRuntimeInit() == 0i32, "T7.reinit: clean re-init succeeds")
        check(CJCJ_MCC_GetGCCount() == 0u64 && CJCJ_MCC_GetAllocatedHeapSize() == 0u64,
            "T7.reinit: telemetry cleanly zeroed on fresh init")
        check(CJCJ_MRT_CjRuntimeFini() == 0i32, "T7.reinit: final shutdown clean")
    }
}

main(): Int64 {
    testBootAndCallbacks()
    testAllocationHeadersAndTypeInfo()
    testSchedulerAndSafeRegions()
    testShutdownAndReinit()

    println("[rt_api_e2e_test] passed=${g_pass} failed=${g_fail}")
    if (g_fail != 0) {
        return 1
    }
    return 0
}
