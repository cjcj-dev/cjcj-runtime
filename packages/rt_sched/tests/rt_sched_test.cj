// Comprehensive Unit & Multi-Threaded Concurrency Test Suite for `rt_sched`
// (`work_deque.cj`, `handshake.cj`, `cjthread.cj`).

package rt_sched_test

import rt_sched.*
import rt_mem.{rawReadU8, rawWriteU8, rawReadU64, rawWriteU64, rawMemZero}

func failTest(name: String, detail: String): Unit {
    eprintln("[FAIL] ${name}: ${detail}")
    throw Exception("${name}: ${detail}")
}

func expectEqU64(name: String, actual: UInt64, expected: UInt64): Unit {
    if (actual != expected) {
        failTest(name, "expected ${expected}, got ${actual}")
    }
}

func expectEqI64(name: String, actual: Int64, expected: Int64): Unit {
    if (actual != expected) {
        failTest(name, "expected ${expected}, got ${actual}")
    }
}

func expectEqI32(name: String, actual: Int32, expected: Int32): Unit {
    if (actual != expected) {
        failTest(name, "expected ${expected}, got ${actual}")
    }
}

func expectTrue(name: String, cond: Bool): Unit {
    if (!cond) {
        failTest(name, "expected true, got false")
    }
}

func expectFalse(name: String, cond: Bool): Unit {
    if (cond) {
        failTest(name, "expected false, got true")
    }
}

// ---------------------------------------------------------------------------
// `@C` callbacks for `HandshakeOperation` tests (zero heap closure capture!)
// ---------------------------------------------------------------------------

@C
func hsIncrementCtxCallback(
    target: CPointer<HandshakeTargetMutator>,
    ctx: CPointer<Unit>
): Unit {
    unsafe {
        if (ctx.isNotNull()) {
            let counterPtr = CPointer<UInt64>(ctx)
            let addend: UInt64 = if (target.isNotNull()) { target.read().mutatorId } else { 1 }
            let _ = atomicFetchAddU64(counterPtr, addend, MEMORY_ORDER_ACQ_REL)
        }
    }
}

@C
func hsCountOneCallback(
    target: CPointer<HandshakeTargetMutator>,
    ctx: CPointer<Unit>
): Unit {
    unsafe {
        if (target.isNull()) {}
        if (ctx.isNotNull()) {
            let counterPtr = CPointer<UInt64>(ctx)
            let _ = atomicFetchAddU64(counterPtr, 1, MEMORY_ORDER_ACQ_REL)
        }
    }
}

// ---------------------------------------------------------------------------
// 1. ABI Layout & Cache-Line Isolation Tests
// ---------------------------------------------------------------------------

func testAbiOffsetsAndSizes(): Unit {
    unsafe {
        // Verify `WorkStealDeque` 3 x 128B cache-line blocks (384 bytes total).
        let dqArr = LibC.malloc<WorkStealDeque>(count: 2)
        let dq0 = UInt64(dqArr.toUIntNative())
        let dq1 = UInt64((dqArr + 1).toUIntNative())
        expectEqU64("WorkStealDeque.sizeof", dq1 - dq0, UInt64(DEQUE_STRUCT_BYTE_SIZE))
        LibC.free(dqArr)

        // Verify `CJThreadContextX86_64` size == 0x48 (72 bytes) and `CJThreadContextAArch64` == 0xC0 (192 bytes).
        let ctxX64 = LibC.malloc<CJThreadContextX86_64>(count: 2)
        expectEqU64(
            "CJThreadContextX86_64.sizeof",
            UInt64((ctxX64 + 1).toUIntNative()) - UInt64(ctxX64.toUIntNative()),
            0x48
        )
        LibC.free(ctxX64)

        let ctxArm = LibC.malloc<CJThreadContextAArch64>(count: 2)
        expectEqU64(
            "CJThreadContextAArch64.sizeof",
            UInt64((ctxArm + 1).toUIntNative()) - UInt64(ctxArm.toUIntNative()),
            0xC0
        )
        LibC.free(ctxArm)

        // Verify `CarrierThreadABI` assembly offsets (`cjthread @ 0x10`, `cjthread0 @ 0x18`)
        // by writing sentinel values and reading raw words at exact byte offsets.
        let carrier = LibC.malloc<CarrierThreadABI>(count: 1)
        var cVal = CarrierThreadABI()
        cVal.cjthread = 0xCAFEBABE11112222
        cVal.cjthread0 = 0xDEADBEEF33334444
        carrier.write(cVal)
        let cBytes = CPointer<UInt8>(carrier)
        expectEqU64(
            "CarrierThreadABI.cjthread@0x10",
            CPointer<UInt64>(cBytes + THREAD_CJTHREAD_OFFSET).read(),
            0xCAFEBABE11112222
        )
        expectEqU64(
            "CarrierThreadABI.cjthread0@0x18",
            CPointer<UInt64>(cBytes + THREAD_CJTHREAD0_OFFSET).read(),
            0xDEADBEEF33334444
        )
        LibC.free(carrier)

        // Verify `CJThreadControlBlock` assembly & LLVM lock-fastpath offsets:
        // `thread @ 0x10`, `context.rsp @ 0x18`, `context.rip @ 0x30`, `id @ 0x150` (336).
        let cb = LibC.malloc<CJThreadControlBlock>(count: 1)
        var cbVal = CJThreadControlBlock()
        cbVal.thread = 0x1122334455667788
        cbVal.context.rsp = 0x7FFF00001000
        cbVal.context.rip = 0x004000002000
        cbVal.id = 0x99AABBCCDDEEFF01
        cb.write(cbVal)
        let cbBytes = CPointer<UInt8>(cb)
        expectEqU64(
            "CJThreadControlBlock.thread@0x10",
            CPointer<UInt64>(cbBytes + CJTHREAD_THREAD_OFFSET).read(),
            0x1122334455667788
        )
        expectEqU64(
            "CJThreadControlBlock.context.rsp@0x18",
            CPointer<UInt64>(cbBytes + CJTHREAD_CONTEXT_OFFSET).read(),
            0x7FFF00001000
        )
        expectEqU64(
            "CJThreadControlBlock.context.rip@0x30",
            CPointer<UInt64>(cbBytes + CJTHREAD_CONTEXT_OFFSET + 0x18).read(),
            0x004000002000
        )
        expectEqU64(
            "CJThreadControlBlock.id@0x150",
            CPointer<UInt64>(cbBytes + CJTHREAD_ID_OFFSET_X86_64).read(),
            0x99AABBCCDDEEFF01
        )
        LibC.free(cb)
    }
    println("[PASS] testAbiOffsetsAndSizes")
}

// ---------------------------------------------------------------------------
// 2. Chase-Lev `WorkStealDeque` Unit & Concurrency Tests
// ---------------------------------------------------------------------------

func testWorkDequeSingleThreadAndGrow(): Unit {
    unsafe {
        let dq = LibC.malloc<WorkStealDeque>(count: 1)
        let buf16 = LibC.malloc<UInt64>(count: 16)

        // Reject non-power-of-two capacities.
        expectFalse("dequeInit(0)", dequeInit(dq, buf16, 0))
        expectFalse("dequeInit(12)", dequeInit(dq, buf16, 12))
        expectTrue("dequeInit(16)", dequeInit(dq, buf16, 16))
        expectTrue("dequeIsEmpty", dequeIsEmpty(dq))

        // Fill to capacity (16 items: 100..115), verify 17th returns false cleanly.
        var i: UInt64 = 0
        while (i < 16) {
            expectTrue("pushBottom", pushBottom(dq, 100 + i))
            i = i + 1
        }
        expectFalse("pushBottom.overflow", pushBottom(dq, 999))
        expectEqU64("dequeApproxLen.full", dequeApproxLen(dq), 16)

        // Owner pops LIFO from bottom (`115, 114`); thief steals FIFO from top (`100, 101`).
        let p1 = popBottom(dq)
        expectTrue("popBottom.115", p1.ok)
        expectEqU64("popBottom.val1", p1.item, 115)
        let p2 = popBottom(dq)
        expectTrue("popBottom.114", p2.ok)
        expectEqU64("popBottom.val2", p2.item, 114)

        let s1 = stealTop(dq)
        expectEqI32("stealTop.100", s1.status, DEQUE_STEAL_SUCCESS)
        expectEqU64("stealTop.val1", s1.item, 100)
        let s2 = stealTop(dq)
        expectEqI32("stealTop.101", s2.status, DEQUE_STEAL_SUCCESS)
        expectEqU64("stealTop.val2", s2.item, 101)
        expectEqU64("dequeApproxLen.12", dequeApproxLen(dq), 12)

        // Batch half-steal: 12 items -> steals ceil(12/2) == 6 items (`102..107`) in FIFO order.
        let batchOut = LibC.malloc<UInt64>(count: 16)
        let stolen = stealHalfBatch(dq, batchOut, 16)
        expectEqU64("stealHalfBatch.count", stolen, 6)
        var k: UInt64 = 0
        while (k < 6) {
            expectEqU64("stealHalfBatch.fifo", (batchOut + Int64(k)).read(), 102 + k)
            k = k + 1
        }
        expectEqU64("dequeApproxLen.6", dequeApproxLen(dq), 6)

        // Push 10 more (`200..209`) to force wrap-around past index 16, then grow 16 -> 64!
        var j: UInt64 = 0
        while (j < 10) {
            expectTrue("pushBottom.wrap", pushBottom(dq, 200 + j))
            j = j + 1
        }
        expectEqU64("dequeApproxLen.wrapped16", dequeApproxLen(dq), 16)

        let buf64 = LibC.malloc<UInt64>(count: 64)
        let desc64 = LibC.malloc<DequeRingDesc>(count: 1)
        let gr = dequeGrowWithDesc(dq, desc64, buf64, 64)
        expectTrue("dequeGrowWithDesc", gr.ok)
        expectEqU64("retiredRing==inlineRing", UInt64(gr.retiredRing.toUIntNative()), UInt64(dequeInlineRingPtr(dq).toUIntNative()))
        expectEqU64("retired==buf16", UInt64(gr.retiredBuf.toUIntNative()), UInt64(buf16.toUIntNative()))
        expectEqU64("dequeCapacity.64", dequeCapacity(dq), 64)
        expectTrue("pushBottom.afterGrow", pushBottom(dq, 300))
        expectEqU64("dequeApproxLen.17", dequeApproxLen(dq), 17)

        // Verify LIFO order across grown boundary: 300, 209..200, 113..108.
        let p300 = popBottom(dq)
        expectTrue("pop.300", p300.ok)
        expectEqU64("pop.300.val", p300.item, 300)
        var r: Int64 = 9
        while (r >= 0) {
            let pr = popBottom(dq)
            expectTrue("pop.200s", pr.ok)
            expectEqU64("pop.200s.val", pr.item, 200 + UInt64(r))
            r = r - 1
        }
        var r2: Int64 = 113
        while (r2 >= 108) {
            let pr = popBottom(dq)
            expectTrue("pop.100s", pr.ok)
            expectEqU64("pop.100s.val", pr.item, UInt64(r2))
            r2 = r2 - 1
        }
        // Empty boundary checks on both `popBottom` and `stealTop`.
        expectFalse("popBottom.empty", popBottom(dq).ok)
        expectEqI32("stealTop.empty", stealTop(dq).status, DEQUE_STEAL_EMPTY)

        // Single-element (`t == b`) arbitration path test.
        expectTrue("push.single", pushBottom(dq, 777))
        let ps1 = popBottom(dq)
        expectTrue("pop.single", ps1.ok)
        expectEqU64("pop.single.val", ps1.item, 777)
        expectFalse("pop.afterSingle", popBottom(dq).ok)

        expectTrue("push.single2", pushBottom(dq, 888))
        let ss2 = stealTop(dq)
        expectEqI32("steal.single2", ss2.status, DEQUE_STEAL_SUCCESS)
        expectEqU64("steal.single2.val", ss2.item, 888)
        expectFalse("pop.afterStealSingle", popBottom(dq).ok)

        LibC.free(batchOut)
        LibC.free(buf16)
        LibC.free(buf64)
        LibC.free(desc64)
        LibC.free(dq)
    }
    println("[PASS] testWorkDequeSingleThreadAndGrow")
}

// Regression test for #405: live concurrent `dequeGrowWithDesc` (`16 -> 32 -> 64 -> ...`)
// racing directly against 4 thief threads running `stealTop` & `stealHalfBatch`
// AND owner `popBottom` across 30,000 tasks. Verifies `ringPtr` atomic publication
// never overwrites concurrent `top` updates or tears `(buffer, mask)`.
func testWorkDequeConcurrentGrowAndSteal(): Unit {
    unsafe {
        let totalItems: Int64 = 30000
        let thiefCount: Int64 = 4
        let initialCap: UInt64 = 16
        let maxGrows: Int64 = 12

        let dq = LibC.malloc<WorkStealDeque>(count: 1)
        let initRingBuf = LibC.malloc<UInt64>(count: Int64(initialCap))
        expectTrue("dequeInit.growMT", dequeInit(dq, initRingBuf, initialCap))

        // Pre-allocate off-heap ring descriptors & backing buffers to keep live
        // growth 100% `@NoHeapAlloc` and retain old rings until thieves finish.
        let growDescs = LibC.malloc<DequeRingDesc>(count: maxGrows)
        let growBufs = LibC.malloc<CPointer<UInt64>>(count: maxGrows)
        var gIdx: Int64 = 0
        var capCursor: UInt64 = initialCap * 2
        while (gIdx < maxGrows) {
            (growBufs + gIdx).write(LibC.malloc<UInt64>(count: Int64(capCursor)))
            capCursor = capCursor * 2
            gIdx = gIdx + 1
        }

        let seen = LibC.malloc<UInt32>(count: totalItems + 1)
        var z: Int64 = 0
        while (z <= totalItems) {
            (seen + z).write(0)
            z = z + 1
        }
        let producerDone = LibC.malloc<UInt32>(count: 1)
        producerDone.write(0)
        let readyThieves = LibC.malloc<Int32>(count: 1)
        readyThieves.write(0)

        let thieves = Array<Future<UInt64>>(thiefCount, { tid =>
            spawn {
                var localCount: UInt64 = 0
                unsafe {
                    let _ = atomicFetchAddI32(readyThieves, 1, MEMORY_ORDER_ACQ_REL)
                    let batchBuf = LibC.malloc<UInt64>(count: 8)
                    while (true) {
                        if ((tid & 1) == 0) {
                            let sr = stealTop(dq)
                            if (sr.status == DEQUE_STEAL_SUCCESS) {
                                if (sr.item == 0 || sr.item > UInt64(totalItems)) {
                                    LibC.free(batchBuf)
                                    return 0xFFFFFFFFFFFFFFFF_u64
                                }
                                let _ = atomicFetchAddI32(
                                    CPointer<Int32>(seen + Int64(sr.item)), 1, MEMORY_ORDER_RELAXED)
                                localCount = localCount + 1
                            } else if (sr.status == DEQUE_STEAL_EMPTY) {
                                if (atomicLoadU32(producerDone, MEMORY_ORDER_ACQUIRE) != 0 &&
                                    dequeIsEmpty(dq)) {
                                    break
                                }
                                cpuPause()
                            }
                        } else {
                            let n = stealHalfBatch(dq, batchBuf, 8)
                            if (n > 0) {
                                var idx: UInt64 = 0
                                while (idx < n) {
                                    let item = (batchBuf + Int64(idx)).read()
                                    if (item == 0 || item > UInt64(totalItems)) {
                                        LibC.free(batchBuf)
                                        return 0xFFFFFFFFFFFFFFFF_u64
                                    }
                                    let _ = atomicFetchAddI32(
                                        CPointer<Int32>(seen + Int64(item)), 1, MEMORY_ORDER_RELAXED)
                                    localCount = localCount + 1
                                    idx = idx + 1
                                }
                            } else {
                                if (atomicLoadU32(producerDone, MEMORY_ORDER_ACQUIRE) != 0 &&
                                    dequeIsEmpty(dq)) {
                                    break
                                }
                                cpuPause()
                            }
                        }
                    }
                    LibC.free(batchBuf)
                }
                return localCount
            }
        })

        while (atomicLoadU32(CPointer<UInt32>(readyThieves), MEMORY_ORDER_ACQUIRE) < UInt32(thiefCount)) {
            cpuPause()
        }

        var ownerCount: UInt64 = 0
        var nextItem: Int64 = 1
        // Seed initial 16 items and wait for at least one thief to steal on-CPU,
        // ensuring thieves are actively racing before live resizes fire!
        while (nextItem <= 16) {
            expectTrue("growMT.seed", pushBottom(dq, UInt64(nextItem)))
            nextItem = nextItem + 1
        }
        while (dequeApproxLen(dq) == 16) {
            cpuPause()
        }

        var growsUsed: Int64 = 0
        var curCap: UInt64 = initialCap
        while (nextItem <= totalItems) {
            // Also force proactive live resizes at milestones (16 -> 32 -> 64 -> 128 -> 256 -> 512)
            // even when fast thieves keep queue occupancy low, plus reactive resize whenever full!
            let forceMilestoneGrow = (growsUsed < 6) && ((nextItem % 800) == 0)
            if (forceMilestoneGrow || !pushBottom(dq, UInt64(nextItem))) {
                if (growsUsed < maxGrows) {
                    let nextCap = curCap * 2
                    let gr = dequeGrowWithDesc(
                        dq,
                        growDescs + growsUsed,
                        (growBufs + growsUsed).read(),
                        nextCap
                    )
                    expectTrue("growMT.liveResize", gr.ok)
                    curCap = nextCap
                    growsUsed = growsUsed + 1
                    if (forceMilestoneGrow) {
                        continue
                    }
                    expectTrue("growMT.pushAfterResize", pushBottom(dq, UInt64(nextItem)))
                } else {
                    let pr = popBottom(dq)
                    if (pr.ok) {
                        let _ = atomicFetchAddI32(
                            CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                        ownerCount = ownerCount + 1
                    }
                    continue
                }
            }
            if ((nextItem % 9) == 0) {
                let pr = popBottom(dq)
                if (pr.ok) {
                    let _ = atomicFetchAddI32(
                        CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                    ownerCount = ownerCount + 1
                }
            }
            nextItem = nextItem + 1
        }

        while (true) {
            let pr = popBottom(dq)
            if (pr.ok) {
                let _ = atomicFetchAddI32(
                    CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                ownerCount = ownerCount + 1
            } else {
                break
            }
        }
        atomicStoreU32(producerDone, 1, MEMORY_ORDER_RELEASE)

        var stolenSum: UInt64 = 0
        for (f in thieves) {
            let cnt = f.get()
            expectTrue("growMT.validItemRange", cnt != 0xFFFFFFFFFFFFFFFF_u64)
            stolenSum = stolenSum + cnt
        }

        expectTrue("growMT.growsExecuted>=6", growsUsed >= 6)
        expectTrue("growMT.ownerNonZero", ownerCount > 0)
        expectTrue("growMT.stolenNonZero", stolenSum > 0)
        expectEqU64("growMT.totalSum", ownerCount + stolenSum, UInt64(totalItems))

        var checkIdx: Int64 = 1
        while (checkIdx <= totalItems) {
            let hits = atomicLoadU32(seen + checkIdx, MEMORY_ORDER_ACQUIRE)
            if (hits != 1) {
                failTest("growMT.exactOnce", "item ${checkIdx} claimed ${hits} times")
            }
            checkIdx = checkIdx + 1
        }

        var freeIdx: Int64 = 0
        while (freeIdx < maxGrows) {
            LibC.free((growBufs + freeIdx).read())
            freeIdx = freeIdx + 1
        }
        LibC.free(growBufs)
        LibC.free(growDescs)
        LibC.free(readyThieves)
        LibC.free(producerDone)
        LibC.free(seen)
        LibC.free(initRingBuf)
        LibC.free(dq)
        println("[PASS] testWorkDequeConcurrentGrowAndSteal (30000 tasks across ${growsUsed} live resizes 16->${curCap}: owner=${ownerCount}, stolen=${stolenSum}, 0 dup/lost)")
    }
}

func testWorkDequeMultiThreadedStress(): Unit {
    unsafe {
        let totalItems: Int64 = 20000
        let thiefCount: Int64 = 4
        let cap: UInt64 = 256

        let dq = LibC.malloc<WorkStealDeque>(count: 1)
        let ring = LibC.malloc<UInt64>(count: Int64(cap))
        expectTrue("dequeInit.mt", dequeInit(dq, ring, cap))

        let seen = LibC.malloc<UInt32>(count: totalItems + 1)
        var z: Int64 = 0
        while (z <= totalItems) {
            (seen + z).write(0)
            z = z + 1
        }
        let claimedTotal = LibC.malloc<UInt64>(count: 1)
        claimedTotal.write(0)
        let producerDone = LibC.malloc<UInt32>(count: 1)
        producerDone.write(0)
        let readyThieves = LibC.malloc<Int32>(count: 1)
        readyThieves.write(0)

        let thieves = Array<Future<UInt64>>(thiefCount, { tid =>
            spawn {
                var localCount: UInt64 = 0
                unsafe {
                    let _ = atomicFetchAddI32(readyThieves, 1, MEMORY_ORDER_ACQ_REL)
                    let batchBuf = LibC.malloc<UInt64>(count: 16)
                    while (true) {
                        if ((tid & 1) == 0) {
                            let sr = stealTop(dq)
                            if (sr.status == DEQUE_STEAL_SUCCESS) {
                                let _ = atomicFetchAddI32(
                                    CPointer<Int32>(seen + Int64(sr.item)), 1, MEMORY_ORDER_RELAXED)
                                localCount = localCount + 1
                            } else if (sr.status == DEQUE_STEAL_EMPTY) {
                                if (atomicLoadU32(producerDone, MEMORY_ORDER_ACQUIRE) != 0 &&
                                    dequeIsEmpty(dq)) {
                                    break
                                }
                                cpuPause()
                            }
                        } else {
                            let n = stealHalfBatch(dq, batchBuf, 8)
                            if (n > 0) {
                                var idx: UInt64 = 0
                                while (idx < n) {
                                    let item = (batchBuf + Int64(idx)).read()
                                    let _ = atomicFetchAddI32(
                                        CPointer<Int32>(seen + Int64(item)), 1, MEMORY_ORDER_RELAXED)
                                    localCount = localCount + 1
                                    idx = idx + 1
                                }
                            } else {
                                if (atomicLoadU32(producerDone, MEMORY_ORDER_ACQUIRE) != 0 &&
                                    dequeIsEmpty(dq)) {
                                    break
                                }
                                cpuPause()
                            }
                        }
                    }
                    LibC.free(batchBuf)
                    let _ = atomicFetchAddU64(claimedTotal, localCount, MEMORY_ORDER_ACQ_REL)
                }
                return localCount
            }
        })

        // Wait for all 4 thief threads to enter the steal loop so concurrent races
        // are genuinely exercised (never fake-green `stolen=0`!).
        while (atomicLoadU32(CPointer<UInt32>(readyThieves), MEMORY_ORDER_ACQUIRE) < UInt32(thiefCount)) {
            cpuPause()
        }

        var ownerCount: UInt64 = 0
        var nextItem: Int64 = 1
        // Seed initial batch and wait for at least one thief carrier to steal on-CPU
        // so `stolenSum > 0` is deterministic even under heavy host CPU oversubscription.
        while (nextItem <= 64) {
            expectTrue("pushBottom.seed", pushBottom(dq, UInt64(nextItem)))
            nextItem = nextItem + 1
        }
        while (dequeApproxLen(dq) == 64) {
            cpuPause()
        }
        while (nextItem <= totalItems) {
            if (pushBottom(dq, UInt64(nextItem))) {
                if ((nextItem % 7) == 0) {
                    cpuPause()
                    let pr = popBottom(dq)
                    if (pr.ok) {
                        let _ = atomicFetchAddI32(
                            CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                        ownerCount = ownerCount + 1
                    }
                }
                nextItem = nextItem + 1
            } else {
                let pr = popBottom(dq)
                if (pr.ok) {
                    let _ = atomicFetchAddI32(
                        CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                    ownerCount = ownerCount + 1
                }
            }
        }
        while (true) {
            let pr = popBottom(dq)
            if (pr.ok) {
                let _ = atomicFetchAddI32(
                    CPointer<Int32>(seen + Int64(pr.item)), 1, MEMORY_ORDER_RELAXED)
                ownerCount = ownerCount + 1
            } else {
                break
            }
        }
        atomicStoreU32(producerDone, 1, MEMORY_ORDER_RELEASE)

        var stolenSum: UInt64 = 0
        for (f in thieves) {
            stolenSum = stolenSum + f.get()
        }

        expectEqU64("ChaseLev.MT.totalSum", ownerCount + stolenSum, UInt64(totalItems))
        expectTrue("ChaseLev.MT.ownerNonZero", ownerCount > 0)
        expectTrue("ChaseLev.MT.stolenNonZero", stolenSum > 0)
        var checkIdx: Int64 = 1
        while (checkIdx <= totalItems) {
            let hits = atomicLoadU32(seen + checkIdx, MEMORY_ORDER_ACQUIRE)
            if (hits != 1) {
                failTest("ChaseLev.MT.exactOnce", "item ${checkIdx} claimed ${hits} times")
            }
            checkIdx = checkIdx + 1
        }

        LibC.free(readyThieves)
        LibC.free(producerDone)
        LibC.free(claimedTotal)
        LibC.free(seen)
        LibC.free(ring)
        LibC.free(dq)
        println("[PASS] testWorkDequeMultiThreadedStress (20000 tasks: owner=${ownerCount}, stolen=${stolenSum}, 0 dup/lost)")
    }
}

// ---------------------------------------------------------------------------
// 3. Unified ZGC-Aligned `Handshake` Unit & Concurrency Tests
// ---------------------------------------------------------------------------

func testHandshakeFilterQueueAndSpinYield(): Unit {
    expectEqI64("spinTime(1 CPU / UP)", handshakeComputeSpinTimeNs(1), 0)
    expectEqI64("spinTime(2 CPUs)", handshakeComputeSpinTimeNs(2), 5000)
    expectEqI64("spinTime(8 CPUs)", handshakeComputeSpinTimeNs(8), 35000)
    expectEqI64("spinTime(32 CPUs capped)", handshakeComputeSpinTimeNs(32), 100000)

    // Positive control for bare-metal `cj_sys_syscall6` + `rt_sys.KernelTimespec`
    // monotonic clock (`clock_gettime`) and sleep (`clock_nanosleep`) with zero `.c` shims.
    let t0 = schedMonotonicNanos()
    expectTrue("schedMonotonicNanos.positive", t0 > 0)
    schedSleepNanos(200000)
    let t1 = schedMonotonicNanos()
    expectTrue("schedSleepNanos.advancesClock", t1 >= t0 + 100000)

    unsafe {
        let q = LibC.malloc<HandshakeFilterQueue>(count: 1)
        let pool = LibC.malloc<HandshakeQueueNode>(count: 8)
        let dummyOps = LibC.malloc<HandshakeOperation>(count: 4)
        let op1 = dummyOps + 0
        let op2 = dummyOps + 1
        let op3 = dummyOps + 2
        let opOther = dummyOps + 3

        expectTrue("filterQueueInit", filterQueueInit(q, pool, 8))
        expectTrue("filterQueueIsEmpty", filterQueueIsEmpty(q))

        // Push op1, op2, op3 -> FIFO oldest must be op1!
        expectTrue("push.op1", filterQueuePush(q, op1, 1))
        expectTrue("push.op2", filterQueuePush(q, op2, 2))
        expectTrue("push.op3", filterQueuePush(q, op3, 3))
        expectFalse("filterQueueIsEmpty.nonEmpty", filterQueueIsEmpty(q))
        expectTrue("contains.op2", filterQueueContainsOp(q, op2))
        expectFalse("contains.opOther", filterQueueContainsOp(q, opOther))

        let oldest = filterQueuePeekOldest(q)
        expectEqU64("peekOldest==op1", UInt64(oldest.op.toUIntNative()), UInt64(op1.toUIntNative()))
        expectEqU64("peekOldest.inc==1", oldest.expectedIncarnation, 1)

        // Filtered pop of interior element op2 leaves [op1 (oldest), op3 (newest)].
        let mid = filterQueuePopMatching(q, op2)
        expectEqU64("popMatching(op2)", UInt64(mid.op.toUIntNative()), UInt64(op2.toUIntNative()))
        expectFalse("contains.op2.after", filterQueueContainsOp(q, op2))

        let p1 = filterQueuePopMatching(q, CPointer<HandshakeOperation>())
        expectEqU64("popFIFO.op1", UInt64(p1.op.toUIntNative()), UInt64(op1.toUIntNative()))
        let p3 = filterQueuePopMatching(q, CPointer<HandshakeOperation>())
        expectEqU64("popFIFO.op3", UInt64(p3.op.toUIntNative()), UInt64(op3.toUIntNative()))
        expectTrue("emptyAfterDrain", filterQueueIsEmpty(q))

        // Exercise 512 push/pop cycles on the 8-slot pool to prove zero slot leak & tag progression.
        var round: UInt64 = 1
        while (round <= 512) {
            expectTrue("cycle.push", filterQueuePush(q, op1, round))
            let popped = filterQueuePopMatching(q, CPointer<HandshakeOperation>())
            expectEqU64("cycle.pop.inc", popped.expectedIncarnation, round)
            round = round + 1
        }
        expectTrue("emptyAfter512", filterQueueIsEmpty(q))

        LibC.free(dummyOps)
        LibC.free(pool)
        LibC.free(q)
    }
    println("[PASS] testHandshakeFilterQueueAndSpinYield")
}

func testHandshakeStateMachineAndPolls(): Unit {
    unsafe {
        let count: Int64 = 3
        let mutators = LibC.malloc<HandshakeTargetMutator>(count: count)
        let states = LibC.malloc<HandshakeState>(count: count)
        let pools = LibC.malloc<HandshakeQueueNode>(count: count * 16)
        let pollWords = LibC.malloc<UInt64>(count: count)
        let pollSlots = LibC.malloc<CPointer<UInt64>>(count: count)
        let statePtrs = LibC.malloc<CPointer<HandshakeState>>(count: count)
        let scratchPtrs = LibC.malloc<CPointer<HandshakeState>>(count: count)
        let opSlot = LibC.malloc<HandshakeOperation>(count: 1)
        let requester = LibC.malloc<HandshakeTargetMutator>(count: 1)
        let reqPoll = LibC.malloc<UInt64>(count: 1)
        targetMutatorInit(requester, 99, 1, reqPoll)
        let vmThread = LibC.malloc<HandshakeTargetMutator>(count: 1)
        let vmThreadPoll = LibC.malloc<UInt64>(count: 1)
        targetMutatorInit(vmThread, 100, 1, vmThreadPoll)

        var i: Int64 = 0
        while (i < count) {
            targetMutatorInit(mutators + i, UInt64(i + 1), 10, pollWords + i)
            expectTrue(
                "handshakeStateInit",
                handshakeStateInit(states + i, mutators + i, pools + (i * 16), 16)
            )
            (pollSlots + i).write(pollWords + i)
            (statePtrs + i).write(states + i)
            i = i + 1
        }

        let reg = LibC.malloc<HandshakePollRegistry>(count: 1)
        var regVal = HandshakePollRegistry()
        regVal.globalSyncTriggered = 0
        regVal.tlsPollSlots = pollSlots
        regVal.slotCount = UInt64(count)
        reg.write(regVal)

        // Reset watermarkStarted = 0 on mutator 0 & requester to verify `handshakeOpPrepare`
        // starts watermark processing on both (`Handshake.cpp:50-59`, HotSpot `handshake.cpp:316-330`).
        var m0 = mutators.read()
        m0.watermarkStarted = 0
        mutators.write(m0)
        var reqVal = requester.read()
        reqVal.watermarkStarted = 0
        requester.write(reqVal)

        // 1. Remote `executeHandshakeOne` while mutator 0 is in safe region (`inSafe == 1`).
        let sumCounter = LibC.malloc<UInt64>(count: 1)
        sumCounter.write(0)
        expectTrue(
            "executeHandshakeOne",
            executeHandshakeOne(
                opSlot,
                scratchPtrs,
                hsIncrementCtxCallback,
                CPointer<Unit>(sumCounter),
                states,
                requester,
                vmThread,
                reg,
                4
            )
        )
        expectEqU64("one.sum==1", sumCounter.read(), 1)
        expectEqU64("target.watermarkStarted", UInt64(mutators.read().watermarkStarted), 1)
        expectEqU64("requester.watermarkStarted", UInt64(requester.read().watermarkStarted), 1)

        // 2. Self-processing when mutator 1 is unsafe (`inSafe == 0`):
        //    `handshakeTryProcess` MUST decline while unsafe; `handshakeProcessBySelf` completes it!
        handshakeLeaveSafe(states + 1)
        handshakeOpInit(
            opSlot,
            hsIncrementCtxCallback,
            CPointer<Unit>(sumCounter),
            mutators + 1,
            requester
        )
        expectTrue("addOp.unsafe", handshakeAddOperation(states + 1, opSlot, reg))
        expectEqU64("pollWord[1].armed", (pollWords + 1).read(), TLS_POLL_BIT)
        expectFalse("tryProcess.declinesWhenUnsafe", handshakeTryProcess(states + 1, requester))
        expectFalse("selfOp.notYetCompleted", handshakeOpIsCompleted(opSlot))

        expectFalse("processBySelf.sync", handshakeProcessBySelf(states + 1))
        expectTrue("selfOp.completed", handshakeOpIsCompleted(opSlot))
        expectEqU64("sum==1+2", sumCounter.read(), 3)
        handshakeEnterSafe(states + 1)

        // 3. Incarnation-mismatch & GC-detached safety:
        targetSetGCDetached(mutators + 2, true)
        let issued = executeHandshakeAll(
            opSlot,
            hsIncrementCtxCallback,
            CPointer<Unit>(sumCounter),
            statePtrs,
            scratchPtrs,
            UInt64(count),
            requester,
            vmThread,
            reg,
            4
        )
        expectEqU64("handshakeAll.skipsDetached", issued, 2)
        expectEqU64("sum==6", sumCounter.read(), 6)

        let newInc = targetReattachNextIncarnation(mutators + 2)
        expectEqU64("reattach.inc==11", newInc, 11)
        handshakeOpInit(
            opSlot,
            hsIncrementCtxCallback,
            CPointer<Unit>(sumCounter),
            mutators + 2,
            requester
        )
        var staleVal = opSlot.read()
        staleVal.targetIncarnation = 10
        opSlot.write(staleVal)
        expectTrue("enqueue.stale", handshakeEnqueueOperation(states + 2, opSlot, 10))
        expectTrue("tryProcess.staleCompletes", handshakeTryProcess(states + 2, requester))
        expectTrue("staleOp.isCompleted", handshakeOpIsCompleted(opSlot))
        expectEqU64("staleOp.skippedClosure", sumCounter.read(), 6)

        // 4. Unified 3-state `updatePollValues`.
        var m1 = (mutators + 1).read()
        m1.watermarkStarted = 1
        m1.lowestWatermark = 0
        (mutators + 1).write(m1)
        expectEqU64(
            "pollWord.disarmed",
            updatePollValues(mutators + 1, states + 1, reg),
            TLS_DISARMED_POLL_WORD
        )
        m1.lowestWatermark = 0x7FFF00004000
        (mutators + 1).write(m1)
        expectEqU64(
            "pollWord.watermark",
            updatePollValues(mutators + 1, states + 1, reg),
            0x7FFF00004000
        )
        setGlobalPollArmed(reg, true)
        expectEqU64(
            "pollWord.armedByGlobal",
            updatePollValues(mutators + 1, states + 1, reg),
            TLS_POLL_BIT
        )
        setGlobalPollArmed(reg, false)

        LibC.free(sumCounter)
        LibC.free(reg)
        LibC.free(vmThreadPoll)
        LibC.free(vmThread)
        LibC.free(reqPoll)
        LibC.free(requester)
        LibC.free(opSlot)
        LibC.free(scratchPtrs)
        LibC.free(statePtrs)
        LibC.free(pollSlots)
        LibC.free(pollWords)
        LibC.free(pools)
        LibC.free(states)
        LibC.free(mutators)
    }
    println("[PASS] testHandshakeStateMachineAndPolls")
}

func testHandshakeMultiThreadedStress(): Unit {
    unsafe {
        let workerCount: Int64 = 4
        let globalRounds: Int64 = 150
        let directRounds: Int64 = 100

        let mutators = LibC.malloc<HandshakeTargetMutator>(count: workerCount)
        let states = LibC.malloc<HandshakeState>(count: workerCount)
        let pools = LibC.malloc<HandshakeQueueNode>(count: workerCount * 32)
        let pollWords = LibC.malloc<UInt64>(count: workerCount)
        let pollSlots = LibC.malloc<CPointer<UInt64>>(count: workerCount)
        let statePtrs = LibC.malloc<CPointer<HandshakeState>>(count: workerCount)
        let scratchPtrs = LibC.malloc<CPointer<HandshakeState>>(count: workerCount)
        let opSlot = LibC.malloc<HandshakeOperation>(count: 1)
        let vmExecutor = LibC.malloc<HandshakeTargetMutator>(count: 1)
        let vmPoll = LibC.malloc<UInt64>(count: 1)
        targetMutatorInit(vmExecutor, 900, 1, vmPoll)

        var i: Int64 = 0
        while (i < workerCount) {
            targetMutatorInit(mutators + i, UInt64(i + 1), 1, pollWords + i)
            expectTrue(
                "mt.handshakeStateInit",
                handshakeStateInit(states + i, mutators + i, pools + (i * 32), 32)
            )
            (pollSlots + i).write(pollWords + i)
            (statePtrs + i).write(states + i)
            i = i + 1
        }

        let reg = LibC.malloc<HandshakePollRegistry>(count: 1)
        var regVal = HandshakePollRegistry()
        regVal.globalSyncTriggered = 0
        regVal.tlsPollSlots = pollSlots
        regVal.slotCount = UInt64(workerCount)
        reg.write(regVal)

        let totalCallbacks = LibC.malloc<UInt64>(count: 1)
        totalCallbacks.write(0)
        let stopWorkers = LibC.malloc<UInt32>(count: 1)
        stopWorkers.write(0)
        let readyWorkers = LibC.malloc<Int32>(count: 1)
        readyWorkers.write(0)

        let workers = Array<Future<Unit>>(workerCount, { wid =>
            spawn {
                unsafe {
                    let _ = atomicFetchAddI32(readyWorkers, 1, MEMORY_ORDER_ACQ_REL)
                    let st = states + wid
                    let mutPtr = mutators + wid
                    let pollPtr = pollWords + wid
                    while (atomicLoadU32(stopWorkers, MEMORY_ORDER_ACQUIRE) == 0) {
                        handshakeLeaveSafe(st)
                        var spins: Int64 = 0
                        while (spins < 32) {
                            if ((atomicLoadU64(pollPtr, MEMORY_ORDER_ACQUIRE) & TLS_POLL_BIT) != 0 ||
                                handshakeHasOperation(st)) {
                                let _ = handshakeProcessBySelf(st)
                                let _ = updatePollValues(mutPtr, st, reg)
                            }
                            spins = spins + 1
                        }
                        if (handshakeHasOperation(st)) {
                            let _ = handshakeProcessBySelf(st)
                        }
                        handshakeEnterSafe(st)
                        cpuPause()
                    }
                }
            }
        })

        while (atomicLoadU32(CPointer<UInt32>(readyWorkers), MEMORY_ORDER_ACQUIRE) < UInt32(workerCount)) {
            cpuPause()
        }

        var r: Int64 = 0
        while (r < globalRounds) {
            let issued = executeHandshakeAll(
                opSlot,
                hsCountOneCallback,
                CPointer<Unit>(totalCallbacks),
                statePtrs,
                scratchPtrs,
                UInt64(workerCount),
                vmExecutor,
                vmExecutor,
                reg,
                4
            )
            expectEqU64("mt.handshakeAll.issued", issued, UInt64(workerCount))
            r = r + 1
        }

        var d: Int64 = 0
        while (d < directRounds) {
            let targetIdx = d % workerCount
            expectTrue(
                "mt.handshakeOne",
                executeHandshakeOne(
                    opSlot,
                    scratchPtrs,
                    hsCountOneCallback,
                    CPointer<Unit>(totalCallbacks),
                    states + targetIdx,
                    vmExecutor,
                    vmExecutor,
                    reg,
                    4
                )
            )
            d = d + 1
        }

        atomicStoreU32(stopWorkers, 1, MEMORY_ORDER_RELEASE)
        for (w in workers) {
            w.get()
        }

        let expectedTotal = UInt64(globalRounds * workerCount + directRounds)
        let actualTotal = atomicLoadU64(totalCallbacks, MEMORY_ORDER_ACQUIRE)
        expectEqU64("Handshake.MT.exactCallbackCount", actualTotal, expectedTotal)

        LibC.free(readyWorkers)
        LibC.free(stopWorkers)
        LibC.free(totalCallbacks)
        LibC.free(reg)
        LibC.free(vmPoll)
        LibC.free(vmExecutor)
        LibC.free(opSlot)
        LibC.free(scratchPtrs)
        LibC.free(statePtrs)
        LibC.free(pollSlots)
        LibC.free(pollWords)
        LibC.free(pools)
        LibC.free(states)
        LibC.free(mutators)
        println("[PASS] testHandshakeMultiThreadedStress (${actualTotal}/${expectedTotal} concurrent handshakes completed)")
    }
}

// ---------------------------------------------------------------------------
// 4. `CJThread` Control Block, L17 256 KiB `StableStack`, Guard State Machine,
//    and `ProcessorCarrierCache` / `ProcessorRunQueue` Tests
// ---------------------------------------------------------------------------

func testCJThreadStableStackAndGuardPolicy(): Unit {
    unsafe {
        let page: UInt64 = 4096
        let latch = LibC.malloc<ReservedSizeLatch>(count: 1)
        reservedLatchInit(latch, STACK_DEFAULT_RESERVED)

        expectFalse("reservedLatchTrySet.tooSmall", reservedLatchTrySet(latch, 2048))
        expectTrue("reservedLatchTrySet.8KiB", reservedLatchTrySet(latch, 8192))
        expectEqU64("reservedLatchFreeze==8192", reservedLatchFreeze(latch), 8192)
        expectFalse("reservedLatchTrySet.afterFreeze", reservedLatchTrySet(latch, 16384))

        expectEqU64("retainTarget(64KiB)", stableStackRetainTarget(64 * 1024, page), 256 * 1024)
        expectEqU64("retainTarget(128KiB)", stableStackRetainTarget(128 * 1024, page), 256 * 1024)
        expectEqU64("retainTarget(512KiB)", stableStackRetainTarget(512 * 1024, page), 512 * 1024)

        let stack = LibC.malloc<CJThreadStack>(count: 1)
        let tlsProtect = LibC.malloc<UInt64>(count: 1)
        tlsProtect.write(0)
        let fakeReservationBase: UInt64 = 0x700000000000
        let reservationLen: UInt64 = CJTHREAD_MAX_STACK_SIZE + page
        let highBase = fakeReservationBase + reservationLen

        expectTrue(
            "stableStackInit.128KiB",
            stableStackInit(
                stack,
                fakeReservationBase,
                reservationLen,
                COSTACK_SIZE_DEFAULT_LINUX_X64,
                page,
                true,
                true,
                latch
            )
        )
        expectEqU64("init.stackTop", stack.read().stackTopAddr, highBase - 128 * 1024)
        expectEqU64("init.protectAddr", stack.read().protectAddr, highBase - 128 * 1024 - page)
        expectEqU64("init.birthGuard", stack.read().stackGuard, highBase - 128 * 1024 + 8192)

        // Grow 128 KiB -> 256 KiB: reset MUST retain 256 KiB with ZERO bytes released!
        expectTrue("grow.256KiB", stableStackCommitGrow(stack, 256 * 1024, page, latch, tlsProtect))
        expectEqU64("grow.256KiB.size", stack.read().stackSize, 256 * 1024)
        let plan256 = stableStackPlanReset(stack, page, latch)
        expectEqI32("plan256.noShrink", plan256.status, STACK_RESET_OK_NO_SHRINK)
        expectEqU64("plan256.releaseBytes==0", plan256.releaseBytes, 0)
        expectTrue("commit256", stableStackCommitReset(stack, plan256, page, latch))
        expectEqU64("retained.256KiB", stack.read().stackSize, 256 * 1024)

        // Grow 256 KiB -> 1 MiB (1024 KiB): reset MUST shrink back to 256 KiB (releasing 768 KiB)!
        expectTrue("grow.1MiB", stableStackCommitGrow(stack, 1024 * 1024, page, latch, tlsProtect))
        let plan1M = stableStackPlanReset(stack, page, latch)
        expectEqI32("plan1M.needsShrink", plan1M.status, STACK_RESET_NEEDS_SHRINK)
        expectEqU64("plan1M.releaseAddr", plan1M.releaseAddr, highBase - 1024 * 1024)
        expectEqU64("plan1M.releaseBytes==768KiB", plan1M.releaseBytes, 768 * 1024)
        expectEqU64("plan1M.newSize==256KiB", plan1M.newStackSize, 256 * 1024)
        expectTrue("commit1M", stableStackCommitReset(stack, plan1M, page, latch))
        expectEqU64("afterShrink.size==256KiB", stack.read().stackSize, 256 * 1024)
        expectEqU64("afterShrink.guard", stack.read().stackGuard, highBase - 256 * 1024 + 8192)

        // HotSpot `stackOverflow.cpp:192-246` expand/recover state machine:
        let birthGuard = stack.read().stackGuard
        expectTrue("guardExpand.1", stackGuardExpand(stack, latch, tlsProtect))
        expectEqU64("guardExpand.guard==top", stack.read().stackGuard, stack.read().stackTopAddr)
        expectEqU64("tlsProtect==top", tlsProtect.read(), stack.read().stackTopAddr)
        expectTrue("guardExpand.idempotent", stackGuardExpand(stack, latch, tlsProtect))
        expectEqU64("guardExpand.stillTop", stack.read().stackGuard, stack.read().stackTopAddr)

        expectFalse(
            "guardRecover.refusesInsideReservedZone",
            stackGuardRecover(stack, stack.read().stackTopAddr + 1024, latch, tlsProtect)
        )
        let corruptPlan = stableStackPlanReset(stack, page, latch)
        expectEqI32("planReset.failsClosedOnUnrecoveredGuard", corruptPlan.status, STACK_RESET_CORRUPT_BIRTH_GUARD)

        expectTrue(
            "guardRecover.okAboveZone",
            stackGuardRecover(stack, birthGuard + 4096, latch, tlsProtect)
        )
        expectEqU64("guardRecover.restored", stack.read().stackGuard, birthGuard)
        expectEqI32("planReset.cleanAfterRecover", stableStackPlanReset(stack, page, latch).status, STACK_RESET_OK_NO_SHRINK)

        LibC.free(tlsProtect)
        LibC.free(stack)
        LibC.free(latch)
    }
    println("[PASS] testCJThreadStableStackAndGuardPolicy")
}

func testProcessorCarrierCacheAndRunQueue(): Unit {
    unsafe {
        let cache = LibC.malloc<ProcessorCarrierCache>(count: 1)
        cache.write(ProcessorCarrierCache())

        expectEqU64("put.c1", carrierCachePutRetired(cache, 0x1001), 0)
        expectEqU64("put.c2", carrierCachePutRetired(cache, 0x1002), 0)
        expectEqU64("put.c3", carrierCachePutRetired(cache, 0x1003), 0)
        expectEqU64("put.c4", carrierCachePutRetired(cache, 0x1004), 0)
        let overflow = carrierCachePutRetired(cache, 0x1005)
        expectEqU64("put.c5.displaced", overflow, 0x1004)

        expectEqU64("thief.stealColdSpare", carrierCacheStealColdSpare(cache), 0x1003)
        expectEqU64("owner.takeRecent", carrierCacheTakeOwner(cache), 0x1005)
        expectEqU64("owner.takeSpare0", carrierCacheTakeOwner(cache), 0x1001)
        expectEqU64("owner.takeSpare1", carrierCacheTakeOwner(cache), 0x1002)
        expectEqU64("owner.empty", carrierCacheTakeOwner(cache), 0)
        LibC.free(cache)

        let rq = LibC.malloc<ProcessorRunQueue>(count: 1)
        let buf = LibC.malloc<UInt64>(count: 4)
        expectTrue("processorRunQueueInit", processorRunQueueInit(rq, buf, 4))

        expectEqU64("enq.T1", processorEnqueueLocal(rq, 0xA1, false), 0)
        expectEqU64("enq.T2", processorEnqueueLocal(rq, 0xA2, false), 0)
        expectEqU64("enq.T3.resched", processorEnqueueLocal(rq, 0xA3, true), 0)

        expectEqU64("pop.1==T2(next)", processorPopLocal(rq), 0xA2)
        expectEqU64("pop.2==T3(lifo)", processorPopLocal(rq), 0xA3)
        expectEqU64("pop.3==T1(lifo)", processorPopLocal(rq), 0xA1)
        expectEqU64("pop.4==empty", processorPopLocal(rq), 0)

        LibC.free(buf)
        LibC.free(rq)
    }
    println("[PASS] testProcessorCarrierCacheAndRunQueue")
}

var g_fakeTls: UInt64 = 0u64

@C
func fakeGetTls(): UInt64 {
    return g_fakeTls
}

// Without a processor or a default schedule no timer can be created. The timed wait must then roll back and report
// a timeout, because callers take every other result as a wakeup (cangjie_runtime !2654).
func testWaitqueueTimerFailure(wqAddr: UInt64): Unit {
    var tls: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64)
    var cjt: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64)
    let tlsAddr = UInt64(unsafe { CPointer<UInt8>(inout tls).toUIntNative() })
    rawWriteU64(tlsAddr + UInt64(TLD_CJTHREAD_OFFSET), UInt64(unsafe { CPointer<UInt8>(inout cjt).toUIntNative() }))
    let savedTlsFunc = g_getTlsFunc
    let savedSchedule = g_schedManagerAbi.words[1]
    let getTls: CFunc<() -> UInt64> = fakeGetTls
    g_fakeTls = tlsAddr
    g_schedManagerAbi.words[1] = 0u64
    g_getTlsFunc = UInt64(CPointer<Unit>(getTls).toUIntNative())
    let result = schedLiveWaitqueuePark(wqAddr, 1000000, 0u64, 0u64, false)
    g_getTlsFunc = savedTlsFunc
    g_schedManagerAbi.words[1] = savedSchedule
    expectEqI32("wq.timerFailure.timeout", result, WAIT_QUEUE_TIMEOUT_ERR)
    expectEqU64("wq.timerFailure.waitnum0", UInt64(schedLiveWaitqueueGetWaitNum(wqAddr)), 0u64)
}

func testLiveEngineNetpollSemaWaitqueueAndClock(): Unit {
    // 1. Live Linux epoll netpoll create / 0ms wait / exit
    let npfd = schedLiveNetpollCreate()
    expectTrue("netpoll.create", npfd != 0u64)
    var evBuf: VArray<UInt64, $8> = VArray<UInt64, $8>(repeat: 0u64)
    let evAddr = UInt64(unsafe { CPointer<UInt8>(inout evBuf).toUIntNative() })
    let nReady = schedLiveNetpollWait(npfd, evAddr, 4i32, 0i32)
    expectEqI32("netpoll.wait0", nReady, 0i32)
    let _ = schedLiveNetpollExit(npfd)

    // 2. Live Waitqueue lifecycle
    var wqBuf: VArray<UInt64, $9> = VArray<UInt64, $9>(repeat: 0u64)
    let wqAddr = UInt64(unsafe { CPointer<UInt8>(inout wqBuf).toUIntNative() })
    expectEqI32("wq.new", schedLiveWaitqueueNew(wqAddr), 0i32)
    expectEqU64("wq.waitnum0", UInt64(schedLiveWaitqueueGetWaitNum(wqAddr)), 0u64)
    testWaitqueueTimerFailure(wqAddr)
    expectEqI32("wq.del", schedLiveWaitqueueDelete(wqAddr), 0i32)

    // 3. Live Sema non-blocking acquire/release/getValue
    var semBuf: VArray<UInt64, $11> = VArray<UInt64, $11>(repeat: 0u64)
    let semAddr = UInt64(unsafe { CPointer<UInt8>(inout semBuf).toUIntNative() })
    expectEqI32("sema.new", schedLiveSemaNew(semAddr, 2u32), 0i32)
    var valOut: UInt32 = 0u32
    let valOutAddr = UInt64(unsafe { CPointer<UInt8>(inout valOut).toUIntNative() })
    expectEqI32("sema.getval2", schedLiveSemaGetValue(semAddr, valOutAddr), 0i32)
    expectEqU64("sema.val==2", UInt64(valOut), 2u64)
    expectTrue("sema.tryAcq1", schedLiveSemaTryAcquire(semAddr))
    expectTrue("sema.tryAcq2", schedLiveSemaTryAcquire(semAddr))
    expectFalse("sema.tryAcq3.empty", schedLiveSemaTryAcquire(semAddr))
    expectEqI32("sema.release", schedLiveSemaRelease(semAddr), 0i32)
    expectTrue("sema.tryAcqAfterRel", schedLiveSemaTryAcquire(semAddr))
    expectEqI32("sema.del", schedLiveSemaDelete(semAddr), 0i32)

    // 4. Live CJThreadKey creation & monotonic clock / CPU ticks
    var k0: UInt32 = 99u32
    var k1: UInt32 = 99u32
    expectEqI32("key.create0", schedLiveKeyCreate(UInt64(unsafe { CPointer<UInt8>(inout k0).toUIntNative() }), 0u64), 0i32)
    expectEqI32("key.create1", schedLiveKeyCreate(UInt64(unsafe { CPointer<UInt8>(inout k1).toUIntNative() }), 0u64), 0i32)
    expectEqU64("key.k0==0", UInt64(k0), 0u64)
    expectEqU64("key.k1==1", UInt64(k1), 1u64)
    let t0 = schedLiveCurrentNanotimeGet()
    let t1 = schedLiveCurrentNanotimeGet()
    expectTrue("clock.mono", t0 > 0u64 && t1 >= t0)
    expectTrue("ticks.nonzero", schedLiveCurrentCPUTicks() > 0u64)
    println("[PASS] testLiveEngineNetpollSemaWaitqueueAndClock")
}

func testLiveStackGrowOffsetAndQuiescentExit(): Unit {
    unsafe {
        // Build a real default schedule so the test exercises the live stack
        // reservation and the same teardown entry used by the runtime bridge.
        let attr = LibC.malloc<UInt64>(count: 4)
        let attrAddr = UInt64(CPointer<UInt8>(attr).toUIntNative())
        expectEqI32(
            "exit.attrInit",
            schedLiveScheduleAttrInitWithParams(attrAddr, 128, 64, 1u32, false, true),
            0i32
        )
        let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, attrAddr)
        expectTrue("exit.scheduleNew", sch != 0u64)

        // ScheduleNew's bootstrap CJThread is intentionally non-growable. A
        // normal CJThread has the stable reservation used by the ABI entry;
        // keep it off the run queue so teardown remains deterministic.
        let growable = schedLiveTestStackCJThreadNew(sch)
        expectTrue("grow.cjthreadNew", growable != 0u64)
        expectTrue("grow.stackTopByCjt", schedLiveStackAddrGetByCJThrd(growable) != 0u64)
        expectTrue("grow.stackBaseByCjt", schedLiveStackBaseAddrGetByCJThrd(growable) != 0u64)

        let oldTop = schedLiveStackAddrGetByCJThrd(growable)
        let oldSize = schedLiveStackSizeGetByCJThrd(growable)
        var outOffset: UInt64 = 0u64
        let outAddr = UInt64(CPointer<UInt8>(inout outOffset).toUIntNative())
        let growRc = schedLiveTryStackGrowByCJThread(growable, oldSize + 4096u64, outAddr)
        expectEqI32("grow.rc", growRc, 1i32)
        let newTop = schedLiveStackAddrGetByCJThrd(growable)
        expectTrue("grow.moved", newTop < oldTop)
        expectEqU64("grow.outOffset.exact", outOffset, oldTop - newTop)
        expectTrue("grow.outOffset.nonzero", outOffset != 0u64)

        // Drive the lifecycle through RUNNING -> EXITING -> EXITED. The
        // current CJThread is retained for the caller's context return, while
        // schmon, processors, timers, netpoll, and non-current CJThreads are
        // quiesced and released by ScheduleExitMode.
        schedLiveScheduleSetToCurrentThread(sch)
        schedLiveSetSchedulerState(Int32(SCHD_STATE_RUNNING))
        expectEqU64("exit.mode", schedLiveScheduleExitMode(sch), 0u64)
        expectEqU64("exit.schmonThreadId", g_schmonThreadId, 0u64)
        LibC.free(attr)
    }
    println("[PASS] testLiveStackGrowOffsetAndQuiescentExit")
}

// Liveness regression for local spawn publication: the producer never yields
// after spawn, so an idle processor must be woken to run the child.
func testSpawnAndSpinLiveness(): Unit {
    unsafe {
        let done = LibC.malloc<UInt32>(count: 1)
        done.write(0u32)
        let child = spawn {
            unsafe { atomicStoreU32(done, 1u32, MEMORY_ORDER_RELEASE) }
        }
        let deadline = schedLiveCurrentNanotimeGet() + 500_000_000u64
        while (atomicLoadU32(done, MEMORY_ORDER_ACQUIRE) == 0u32 &&
            schedLiveCurrentNanotimeGet() < deadline) {
        }
        expectEqU64(
            "spawnAndSpin.childCompleted",
            UInt64(atomicLoadU32(done, MEMORY_ORDER_ACQUIRE)),
            1u64
        )
        child.get()
        LibC.free(done)
    }
    println("[PASS] testSpawnAndSpinLiveness")
}

@C
func schedLifecycleStartProbe(a0: UInt64, a1: UInt64, a2: UInt64): UInt64 {
    let _ = a0
    let _ = a1
    let _ = a2
    return 0x5A5Au64
}

@C
func schedLifecycleMccTaskNoop(obj: UInt64, ti: UInt64, unused: UInt64): UInt64 {
    let _ = obj
    let _ = ti
    let _ = unused
    return 0u64
}

func testLifecycleCliArgsThreadObjectSnapshotsAndSignals(): Unit {
    // 1. ThreadLocalData ABI layout check (`CJ_MCC_CheckThreadLocalDataOffset`)
    expectTrue("tld.layoutValid", schedLiveVerifyThreadLocalDataLayout())
    expectEqU64("tld.checkZero", schedLiveCheckThreadLocalDataOffset(), 0u64)

    // 2. RuntimeInitWithConfigV1 + CLI Args deep copy + RuntimeStart + Fini
    let _ = schedLiveResetRuntimeStateForTest()
    unsafe {
        let scratch = LibC.malloc<UInt8>(count: 4096)
        rawMemZero(UInt64(scratch.toUIntNative()), 4096u64)
        let base = UInt64(scratch.toUIntNative())

        // Config entry 0: ("cjProcessorNum", "4"), entry 1: ("cjStackSize", "256")
        let k0 = base + 64u64
        let v0 = base + 96u64
        let k1 = base + 128u64
        let v1 = base + 160u64
        let ks0 = "cjProcessorNum"
        let vs0 = "4"
        let ks1 = "cjStackSize"
        let vs1 = "256"
        var i: Int64 = 0
        while (i < ks0.size) { rawWriteU8(k0 + UInt64(i), ks0[i]); i = i + 1 }
        rawWriteU8(v0, vs0[0])
        i = 0
        while (i < ks1.size) { rawWriteU8(k1 + UInt64(i), ks1[i]); i = i + 1 }
        i = 0
        while (i < vs1.size) { rawWriteU8(v1 + UInt64(i), vs1[i]); i = i + 1 }

        rawWriteU64(base, k0)
        rawWriteU64(base + 8u64, v0)
        rawWriteU64(base + 16u64, k1)
        rawWriteU64(base + 24u64, v1)

        let _ = schedLiveRuntimeInitWithConfigV1(base, 2u64)
        expectTrue("lifecycle.inited", schedLiveIsRuntimeInited())
        expectEqU64("lifecycle.cfgProcNum", UInt64(g_rtProcNum), 4u64)
        expectEqU64("lifecycle.cfgStackKB", g_rtCoStackKB, 256u64)

        // CLI args deep copy verification
        let arg0 = base + 256u64
        let arg1 = base + 320u64
        rawWriteU8(arg0, 97u8); rawWriteU8(arg0 + 1u64, 112u8); rawWriteU8(arg0 + 2u64, 112u8)
        rawWriteU8(arg1, 45u8); rawWriteU8(arg1 + 1u64, 120u8)
        let argvTab = base + 384u64
        rawWriteU64(argvTab, arg0)
        rawWriteU64(argvTab + 8u64, arg1)
        let _ = schedLiveSetCommandLineArgs(2i32, argvTab)
        // Mutate source buffer after copy to prove deep-copy isolation
        rawWriteU8(arg0, 90u8)
        let copiedArgv = schedLiveGetCommandLineArgs()
        expectTrue("cli.argvNonNull", copiedArgv != 0u64)
        expectEqU64("cli.argc", UInt64(schedLiveGetCommandLineArgCount()), 2u64)
        let copied0 = rawReadU64(copiedArgv)
        expectEqU64("cli.deepCopyIsolated", UInt64(rawReadU8(copied0)), 97u64)

        // RuntimeStart direct standalone callback
        let startFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = schedLifecycleStartProbe
        let startRet = schedLiveRuntimeStart(UInt64(CPointer<Unit>(startFn).toUIntNative()))
        expectEqU64("lifecycle.startRet", startRet, 0x5A5Au64)

        // Thread object get/set/isInited + ReferenceNanoTime + coErrno
        // Managed startup can populate this carrier's fallback slot. Start
        // the lifecycle fixture with an empty slot and restore it afterwards.
        let savedObject = schedLiveMccGetCurrentCJThreadObject()
        let _ = schedLiveMccSetCurrentCJThreadObject(0u64)
        expectTrue("threadObj.initiallyFalse", !schedLiveMccIsThreadObjectInited())
        let _ = schedLiveMccSetCurrentCJThreadObject(0xCAFE_BABEu64)
        expectTrue("threadObj.afterSetTrue", schedLiveMccIsThreadObjectInited())
        expectEqU64("threadObj.getExact", schedLiveMccGetCurrentCJThreadObject(), 0xCAFE_BABEu64)
        let _ = schedLiveMccSetCurrentCJThreadObject(0u64)
        expectTrue("threadObj.cleared", !schedLiveMccIsThreadObjectInited())
        let _ = schedLiveMccSetCurrentCJThreadObject(savedObject)

        let t0 = schedLiveMccReferenceNanoTime()
        let t1 = schedLiveMccReferenceNanoTime()
        expectTrue("refNanoTime.monotonic", t0 > 0 && t1 >= t0)

        let _ = schedLiveCJThreadErrnoSet(115i32)
        expectEqU64("coErrno.roundtrip", UInt64(schedLiveCJThreadErrnoGet()), 115u64)

        // Thread snapshot capture (current & all)
        let snapBuf = base + 512u64
        let pcsBuf = base + 1024u64
        let curSnap = schedLiveMccGetCurrentThreadSnapshot(snapBuf, pcsBuf, 16)
        expectEqU64("snapshot.currentNonNull", curSnap, snapBuf)
        expectTrue("snapshot.currentIdNonZero", rawReadU64(snapBuf + TSNAP_OFF_ID) != 0u64)
        expectTrue("snapshot.currentFramesGt0", rawReadU64(snapBuf + TSNAP_OFF_FRAME_COUNT) > 0u64)
        let allCnt = schedLiveMccGetAllThreadSnapshot(snapBuf, 8u64, pcsBuf, 16)
        expectTrue("snapshot.allCountGe1", allCnt >= 1u64)

        // Signal stack add/remove (`CJ_MCC_AddSignalHandler` / `CJ_MCC_RemoveSignalHandler`)
        let sigAct = base + 2048u64
        rawWriteU64(sigAct, 0x1234_5678u64)
        let beforeCnt = schedLiveSignalHandlerCount(10i32) // SIGUSR1
        let _ = schedLiveMccAddSignalHandler(10i32, sigAct)
        expectEqU64("sig.addIncremented", UInt64(schedLiveSignalHandlerCount(10i32)), UInt64(beforeCnt + 1u32))
        let _ = schedLiveMccRemoveSignalHandler(10i32, 0x1234_5678u64)
        expectEqU64("sig.removeRestored", UInt64(schedLiveSignalHandlerCount(10i32)), UInt64(beforeCnt))

        // Spawn CJThread via `schedLiveMccNewCJThread` / `schedLiveMccNewCJThreadNoReturn` on sub-scheduler
        let subSch = schedLiveRuntimeNewSubScheduler()
        expectTrue("subSched.created", subSch != 0u64)
        let taskFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = schedLifecycleMccTaskNoop
        let h1 = schedLiveMccNewCJThread(UInt64(CPointer<Unit>(taskFn).toUIntNative()), 0x1111u64, subSch)
        let h2 = schedLiveMccNewCJThreadNoReturn(UInt64(CPointer<Unit>(taskFn).toUIntNative()), 0x2222u64, subSch, 0x3333u64)
        expectTrue("mccNewCJThread.created", h1 != 0u64)
        expectTrue("mccNewCJThreadNoReturn.created", h2 != 0u64)
        expectTrue("mccGetCJThreadNumber >= 2", schedLiveMccGetCJThreadNumber() >= 2u64)
        let stateBefore = rawReadU8(subSch)
        expectTrue("subSched.stop", schedLiveStopSubScheduler(subSch) == 0i8)
        let stateAfter = rawReadU8(subSch)
        // Suspended context with a PC but initially no frame pointer.
        @When[arch == "aarch64"]
        let (stateOff, pcOff, fpOff) = (216u64, 128u64, 112u64)
        @When[arch != "aarch64"]
        let (stateOff, pcOff, fpOff) = (96u64, 48u64, 32u64)
        let parked = base + 3072u64
        rawWriteU8(parked + stateOff, UInt8(CJTHREAD_STATE_PENDING))
        rawWriteU64(parked + pcOff, 0x1234u64)
        let _ = schedLiveCaptureThreadSnapshot(parked, snapBuf, pcsBuf, 1)
        let incomplete = rawReadU64(snapBuf + TSNAP_OFF_FRAME_COUNT)
        rawWriteU64(parked + fpOff, 0x1000u64)
        let _ = schedLiveCaptureThreadSnapshot(parked, snapBuf, pcsBuf, 1)
        expectEqU64("snapshot.parkedFrame", rawReadU64(snapBuf + TSNAP_OFF_FRAME_COUNT), 1u64)
        expectEqU64("snapshot.parkedPc", rawReadU64(pcsBuf), 0x1234u64)
        expectTrue("foreign stop preserves state (${stateBefore}->${stateAfter}), incomplete frames=${incomplete}",
            stateAfter == stateBefore && incomplete == 0u64)

        // Canonical ExclusiveScope.S ABI alignment (THREAD_PROCESSOR_OFFSET == 0x38,
        // 1-arg ExclusiveGetThreadContext, 2-arg ExclusiveExecutor, 4-arg ExclusiveRestore)
        expectEqU64("exclusive.thrOffProcessor", THR_OFF_PROCESSOR, 0x38u64)
        let fakeThr = base + 2560u64
        expectEqU64("exclusive.getThreadContext", schedLiveExclusiveGetThreadContext(fakeThr), fakeThr + THR_OFF_CONTEXT)
        let excCjt = schedLiveMccNewExclusiveCJThread(UInt64(CPointer<Unit>(taskFn).toUIntNative()), 0x4444u64, 0u64)
        expectTrue("exclusive.mccNewCreated", excCjt != 0u64 && schedLiveIsExclusiveCJThread(excCjt))

        // Clean FiniCJRuntime
        expectEqU64("lifecycle.finiOk", UInt64(schedLiveFiniCJRuntime()), 0u64)
        expectTrue("lifecycle.finished", schedLiveIsRuntimeFinished())
        let _ = schedLiveResetRuntimeStateForTest()
        LibC.free(scratch)
    }
    println("[PASS] testLifecycleCliArgsThreadObjectSnapshotsAndSignals")
}

main(): Int64 {
    testAbiOffsetsAndSizes()
    testWorkDequeSingleThreadAndGrow()
    testWorkDequeMultiThreadedStress()
    testWorkDequeConcurrentGrowAndSteal()
    testHandshakeFilterQueueAndSpinYield()
    testHandshakeStateMachineAndPolls()
    testHandshakeMultiThreadedStress()
    testCJThreadStableStackAndGuardPolicy()
    testProcessorCarrierCacheAndRunQueue()
    testLiveEngineNetpollSemaWaitqueueAndClock()
    testLiveStackGrowOffsetAndQuiescentExit()
    testSpawnAndSpinLiveness()
    testLifecycleCliArgsThreadObjectSnapshotsAndSignals()
    println("=== ALL 13 RT_SCHED TEST SUITES PASSED ===")
    return 0
}
