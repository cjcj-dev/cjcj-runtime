"""Check native calling conventions after Cangjie has lowered the package types."""
from pathlib import Path
import re
import sys

root = Path(__file__).resolve().parents[2]
bindings = dict(re.findall(r"^(\w+)=(\w+)$", (root / "src/native_bindings.txt").read_text(), re.M))
bridges = dict(re.findall(r"^PreserveTlsBridge (\w+), (\w+)",
                          (root / "src/cjcj_abi_bridge.S").read_text(), re.M))

# Internal MCC_ calls come from callee-save stubs. Only these two return
# records indirectly. In particular a native void function has no Unit slot.
expected = {
    "MCC_GetCurrentThreadSnapshotImpl": "void(ptr,i64,i64) sret",
    "MCC_GetAllThreadSnapshotImpl": "i64(i64,i64,i64)",
    "MCC_DecodeStackTraceImpl": "void(ptr,i64,i64,i64,i64) sret",
    "CJ_MCC_GetQualifiedName": "void(ptr,ptr)",
    "CJ_MCC_EndCatch": "void()",
    "CJ_MRT_GetCJThreadState": "i64(i64)",
    "IsExclusiveCJThread": "i32(i64)",
    "MRT_EnterSaferegion": "i1(i1)",
    "CJ_MCC_ReadGeneric": "void(i64,i64,i64,i32)",
    "CJ_MCC_WriteGeneric": "void(i64,i64,i64,i32)",
    "CJ_SchdfdInit": "i32(i32,i32)",
    "CJ_SchdfdWakeAll": "void(ptr)",
}
for prefix in ("MRT_", "CJ_MRT_"):
    expected[prefix + "LibraryOnLoad"] = "void(i64,i1)"
    expected[prefix + "LibraryOnLoadRetainedV1"] = "void(i64,i1,i64)"

signatures = {}
in_timer_reset = False
saw_timer_reset = False
timer_reset_has_seq_cst_fence = False
for line in sys.stdin:
    if line.startswith("define "):
        in_timer_reset = "timerResetAt" in line
        if in_timer_reset:
            saw_timer_reset = True
        match = re.search(r"(\w+) @(\w+)\((.*)\) ", line)
        if match:
            result, symbol, params = match.groups()
            args = re.findall(r"(?:^|, )(ptr|i\d+)\b", params)
            suffix = " sret" if "sret(" in params else ""
            signatures[symbol] = f"{result}({','.join(args)}){suffix}"
        continue
    if in_timer_reset:
        if line.startswith("}"):
            in_timer_reset = False
        elif "cj_atomic_fence_seqcst" in line or "fence seq_cst" in line:
            timer_reset_has_seq_cst_fence = True

if not saw_timer_reset:
    sys.exit("Missing timerResetAt definition in runtime.prelink.bc")
if not timer_reset_has_seq_cst_fence:
    sys.exit("FAIL timerResetFence: timerResetAt missing seq_cst fence (Dekker StoreLoad barrier)")

for name in expected:
    if name not in bindings:
        sys.exit(f"Missing native binding for {name}")
for name, target in bindings.items():
    actual = signatures.get(bridges.get(target, target), "")
    if name in expected or actual.endswith(" sret"):
        if actual != expected.get(name):
            sys.exit(f"{name} -> {target}: got {actual}, expected {expected.get(name, 'no sret')}")
print("PASS nativeAliases + timerResetFence")
