// Appended to the shared test fixtures by run_mark_bench.sh. The temporary
// driver records time inside zMarkFollow and zClearWeakReferences.
func benchReport(h: UInt64): Unit {
    let follow = zLd(h + 1800u64)
    let weak = zLd(h + 1808u64)
    let pauses = zLd(h + ZH_STAT_PAUSE_NS)
    let continues = zLd(h + ZH_STAT_MARK_CONTINUES)
    println("follow_ns=${follow} weak_ns=${weak} pause_ns=${pauses} continues=${continues}")
    eq(zLd(h + ZH_STAT_BAD_REFS), 0u64, "no bad edges")
}

func benchPool(m: UInt64): Unit {
    let poll = vmemCommitAnon(4096u64)
    zBindCarrierStack(m, poll + 4096u64, 0u64, poll)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    let _ = vmemRelease(poll, 4096u64)
}

func benchGraph(array: Bool): Unit {
    let h = zHeapCreate(256u64 * MIB, 1024u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 4u64)
    benchPool(m)
    zMutatorResume(m)
    let n = 2097152u64
    if (array) {
        check(fillTable(m, t, n / 2u64), "huge array fits")
    } else {
        // A binary tree, with consecutive children on different 2 MiB
        // pages. Keep just the root after constructing all edges.
        let nodes = vmemCommitAnon(n * 8u64)
        var i = 0u64
        while (i < n) {
            let index = (i % 65536u64) * 32u64 + i / 65536u64
            zSt(nodes + index * 8u64, newNode(m, t, index))
            i++
        }
        i = 1u64
        while (i < n) {
            let parent = zLd(nodes + ((i - 1u64) / 2u64) * 8u64)
            zFieldStore(m, parent + 8u64 + ((i - 1u64) % 2u64) * 8u64, zLd(nodes + i * 8u64))
            i++
        }
        zRootSet(m, 0u64, zLd(nodes))
        let _ = vmemRelease(nodes, n * 8u64)
    }
    major(ZDriver(h), m)
    eq(zLd(h + ZH_STAT_MARKED), if (array) { n + 1u64 } else { n }, "exact graph size")
    benchReport(h)
    finish(h, m)
    let _ = vmemRelease(t.node, 4096u64)
}

func benchWeak(): Unit {
    let h = zRuntimeHeapInit(256u64 * MIB, 1024u64 * MIB, 2u64)
    bindTestCarrier(h)
    let m = zRuntimeCurrentMutator(h)
    zMutatorPark(m)
    benchPool(m)
    zMutatorResume(m)
    let blk = makeMccTypes()
    let n = 524288u64
    let table = zMccNewObjArray(blk + 768u64, Int64(n))
    let handle = zMccCreateExportHandle(table)
    var i = 0u64
    while (i < n) {
        let weak = zMccNewWeakRefObject(blk + 256u64, 16u32)
        let target = zMccNewObject(blk, 32u32)
        let _ = zMccWriteRefFieldWeak(target, weak, weak + 8u64)
        let _ = zMccWriteRefFieldStrong(weak, table, table + 16u64 + i * 8u64)
        i++
    }
    let _ = zMccInvokeGC(false)
    benchReport(h)
    let after = zMccGetExportedRef(handle)
    i = 0u64
    while (i < n) {
        let weak = zMccReadRefField(after, after + 16u64 + i * 8u64)
        if (weak == 0u64 || zMccReadWeakRef(weak, weak + 8u64) != 0u64) {
            check(false, "weak clearing at ${i}")
            break
        }
        i++
    }
    let _ = zMccRemoveExportedRef(handle)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(blk, 4096u64)
}

main(args: Array<String>): Int64 {
    match (args[0]) {
        case "graph" => benchGraph(false)
        case "array" => benchGraph(true)
        case "weak" => benchWeak()
        case "continues" => testStress(20u64 * MIB, true)
        case _ => return 2
    }
    return if (failures == 0) { 0 } else { 1 }
}
