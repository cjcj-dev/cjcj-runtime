"""Generate checks in the disposable build tree so cjc evaluates the real layouts."""
from pathlib import Path
import re
import sys

packages = Path(sys.argv[1])
cycle = packages / "rt_zgc_cycle/src"
heap = cycle / "z_heap.cj"
roots = cycle / "z_roots_live.cj"
fields = []
for path in cycle.glob("*.cj"):
    source = path.read_text()
    offsets = re.findall(r"^\s*(?:public\s+)?const\s+(ZH_\w+)", source, re.M)
    if path != heap and offsets:
        sys.exit(f"{path}: move {offsets} into z_heap.cj")
    fields.extend(offsets)
    if re.search(r"\bconst\s+(?:Z_)?(?:CJT_|MGR_|CTX_|TASK_WATERMARK|TASK_EXCEPTION)", source):
        sys.exit(f"{path}: import the scheduler layout instead of copying it")

# All other slots are single words. Include the reserved padding of both bin arrays.
sizes = {
    "DRIVER_TLS": "16u64",
    "TARGET_SMALL": "16u64 * 8u64",
    "TARGET_MEDIUM": "16u64 * 8u64",
    "COLOR": "7u64 * 8u64",
    "WEAK_SURVIVORS": "Z_STRIPES * 8u64",
    "CACHE_LIST": "UInt64(sizeOf<IntrusiveList>())",
    "VMEM_LIST": "UInt64(sizeOf<IntrusiveList>())",
    "HS_OP": "UInt64(sizeOf<HandshakeOperation>())",
    "HS_REGISTRY": "UInt64(sizeOf<HandshakePollRegistry>())",
    "HS_DRIVER": "UInt64(sizeOf<HandshakeTargetMutator>())",
    "HS_POLL_SLOTS": "Z_MAX_MUTATORS * 8u64",
    "HS_STATES": "Z_MAX_MUTATORS * 8u64",
    "HS_SCRATCH": "Z_MAX_MUTATORS * 8u64",
    "MUTATORS": "Z_MAX_MUTATORS * 8u64",
    "WORKERS": "Z_STRIPES * ZW_SIZE",
    "WORKER_TARGETS": "Z_STRIPES * 128u64",
    "MARK_CACHES": "Z_STRIPES * Z_MARK_CACHE_BYTES",
    "CACHE_BINS": "288u64",
    "VMEM_BINS": "288u64",
}
if not fields or fields[0] != "ZH_HEAP_BASE" or fields[-1] != "ZH_BLOCK_BYTES":
    sys.exit("ZHeap layout must start at HEAP_BASE and end at BLOCK_BYTES")
with (cycle / "layout.cj").open("w") as out:
    print("""package rt_zgc_cycle
import rt_mem.IntrusiveList
import rt_sched.{HandshakeOperation, HandshakePollRegistry, HandshakeTargetMutator}

@C
func heapLayout(): Int32 {
    if (ZH_HEAP_BASE != 0u64 || ZH_BLOCK_BYTES % 4096u64 != 0u64) { return 1i32 }""", file=out)
    for i, (a, b) in enumerate(zip(fields, fields[1:]), 2):
        size = sizes.pop(a[3:], "8u64")
        print(f"    if ({b} % 8u64 != 0u64 || {a} >= {b} || {size} > {b} - {a}) "
              f"{{ return {i}i32 }} // check {a} and {b}", file=out)
    print("    return 0i32\n}", file=out)
if sizes:
    sys.exit(f"Missing ZHeap fields: {list(sizes)}")

# Compare the names visible in the actual walker with values compiled inside rt_sched.
names = """CJT_TLS CJT_OFF_CONTEXT CJT_CTX_SIZE CJT_SP CJT_CTX_FP_OFF CJT_OFF_STATE
CJT_OFF_ARG_SIZE CJT_OFF_ARG_START CJT_OFF_STK_BASE CJT_OFF_STK_TOP CJT_OFF_ALL_PREV
CJT_OFF_ROOT_LOCK TASK_WATERMARK TASK_EXCEPTION CJT_SHARDS SHARD_LIST MGR_SHARDS_BASE
MGR_SHARD_STRIDE LWT_DATA_BYTES""".split()
body = roots.read_text().split("// --- Standalone ZStackWatermark")[1]
with (packages / "rt_sched/layout.cj").open("w") as sched, roots.open("a") as walker:
    print("package rt_sched\n@C\nfunc schedulerOffset(index: Int32): UInt64 {", file=sched)
    print("\n@FastNative\nforeign func schedulerOffset(index: Int32): UInt64", file=walker)
    print("@C\nfunc threadLayout(): Int32 {", file=walker)
    for i, name in enumerate(names, 1):
        if not re.search(rf"\b{name}\b", body):
            sys.exit(f"Stack walker no longer uses {name}")
        print(f"    if (index == {i}i32) {{ return {name} }}", file=sched)
        print(f"    if (unsafe {{ schedulerOffset({i}i32) }} != {name}) {{ return {i}i32 }}", file=walker)
    print("    return !0u64\n}", file=sched)
    print("    return 0i32\n}", file=walker)

# Private native fields in byte order. Keep this independent of the
# production declarations so a coordinated offset drift also fails.
schedule_fields = """
SCH_OFF_STATE 0 4
SCH_OFF_TYPE 4 4
SCH_OFF_ALL_PREV 8 8
SCH_OFF_ALL_NEXT 16 8
SCH_OFF_THREAD0 24 8
SCH_OFF_LAST_CJT 32 8
SCH_OFF_CJT_NUM 40 8
SCH_OFF_PREEMPT_CNT 48 8
SCH_OFF_PREEMPT_SYS_CNT 56 8
SCH_OFF_STK_SIZE 64 8
SCH_OFF_STK_PROTECT 72 4
SCH_OFF_STK_GROW 76 4
SCH_ALLOC_BASE 80 8
SCH_OFF_THR_LOCK 136 4
SCH_OFF_THR_FREE_NUM 140 4
SCH_OFF_THR_STK_SIZE 144 8
SCH_OFF_THR_HEAD_PREV 152 8
SCH_OFF_THR_HEAD_NEXT 160 8
SCH_OFF_ALLTHR_LOCK 172 4
SCH_OFF_ALLTHR_PREV 176 8
SCH_OFF_ALLTHR_NEXT 184 8
SCH_OFF_PROC_NUM 192 4
SCH_OFF_PROC_GROUP 200 8
SCH_OFF_NP_LOCK 208 4
SCH_OFF_NP_CLOSING_LOCK 212 4
SCH_OFF_NP_FD 216 8
SCH_OFF_NP_CLOSING_PD 224 8
SCH_OFF_NOWAIT_FLAG 232 4
SCH_OFF_NOWAIT_NPINIT 236 4
SCH_OFF_NOWAIT_TIMEOUT 240 8
SCH_OFF_NOWAIT_START 248 8
SCH_OFF_PROC_GROUP_BASE 256 8
SCH_OFF_UNBOUND_WORKERS 264 4
SCH_IDLE_LOCK 268 4
SCH_IDLE_HEAD 272 8
SCH_DIRECT 284 4
SCH_STARTING 288 4
SCH_OFF_THR_SEARCH_NUM 384 4
SCH_NEED_SPINNING 388 4
SCH_OFF_PROC_FREE_NUM 512 4
SCH_WAITERS 640 4
SCH_OFF_RUNQ_LOCK 768 4
SCH_OFF_RUNQ_PREV 776 8
SCH_OFF_RUNQ_NEXT 784 8
SCH_OFF_RUNQ_NUM 896 8
SCH_OFF_GFREE_LOCK 1024 4
SCH_OFF_GFREE_NUM 1028 4
SCH_OFF_GFREE_PREV 1032 8
SCH_OFF_GFREE_NEXT 1040 8
SCH_MON_WAIT 1152 4
SCH_RETRY 1156 4
SCH_WIDTH_LIMIT 1280 4
SCH_WIDTH_RECOMMENDED 1284 4
SCH_WIDTH_PEFF 1288 4
SCH_WIDTH_REASON 1292 4
SCH_WIDTH_PHASE 1296 4
SCH_WIDTH_STEPS 1304 8
"""
processor_fields = """
PROC_OFF_ID 0 4
PROC_OFF_RUNNEXT 16 8
PROC_OFF_SCHEDULE 24 8
PROC_OFF_STATE 128 4
PROC_OFF_THREAD 136 8
PROC_OFF_PARRAY0 144 8
PROC_OFF_PARRAY1 152 8
PROC_OFF_PARRAY2 160 8
PROC_OFF_PARRAY3 168 8
PROC_OFF_LAST_SCHED_CNT 176 8
PROC_OFF_LAST_TIME 184 8
PROC_OFF_FNUM 256 4
PROC_OFF_STEAL_CUR 260 4
PROC_OFF_FHEAD_PREV 264 8
PROC_OFF_FHEAD_NEXT 272 8
PROC_OFF_NEXT_TID 280 8
PROC_OFF_END_TID 288 8
PROC_OFF_HANDOFFS 296 8
PROC_OFF_SCHED_CNT 304 8
PROC_DIRECT 312 4
PROC_OFF_SLAB_LOCK 384 4
PROC_OFF_SLAB_LIST 392 16
PROC_OFF_IDLE_NEXT 408 8
PROC_OFF_INDEX 416 4
PROC_OFF_SPARES 420 4
PROC_OFF_CACHE_SLABS 424 4
PROC_OFF_DEQUE 512 384
PROC_OFF_DEQUE_BUF 896 4096
"""

with (packages / "rt_sched/layout.cj").open("a") as sched:
    print("@C\nfunc schedulerLayout(): Int32 {", file=sched)
    code = 1
    for fields, limit in [(schedule_fields, 1408), (processor_fields, 4992)]:
        end = 0
        for row in fields.splitlines():
            if not row:
                continue
            name, offset, size = row.split()
            offset, size = int(offset), int(size)
            assert end <= offset and offset % min(size, 8) == 0, name
            end = offset + size
            assert end <= limit, name
            print(f"    if ({name} != {offset}u64) {{ return {code}i32 }}", file=sched)
            code += 1
    print("""    if (SCH_MASKS != 1408u64 || IDLE_MASK != 0u64 || TIMER_MASK != 4u64 ||
        MGR_SHARD_STRIDE != 128u64 ||
        PROC_OFF_CJT_NEXT != PROC_OFF_RUNNEXT || THR_OFF_PROCESSOR != 56u64 ||
        PROC_TOTAL_SIZE != 4992u64 || PROC_RUNQ_CAP != 512u64 ||
        UInt64(sizeOf<WorkStealDeque>()) != 384u64 || DEQUE_TOP_BYTE_OFFSET != 128 ||
        DEQUE_BOTTOM_BYTE_OFFSET != 256) { return 120i32 }
    return 0i32
}""", file=sched)
