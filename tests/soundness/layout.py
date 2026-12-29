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
