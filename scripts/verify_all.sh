#!/usr/bin/env bash
# Unified build, zero-allocation disassembly audit, and test verification harness
# for ALL 12 `cjcj-runtime` packages (`rt_asm`, `rt_sys`, `rt_mem`, `rt_obj`,
# `rt_zgc`, `rt_sched`, `rt_wasm`) + Layer 4 `rt_api` end-to-end integration test.
#
# Usage:
#   bash /root/cj_build/cjcj-runtime/scripts/verify_all.sh
#
# Uses the v0.0.8-compatible local SDK plus the freestanding inline-asm compiler
# overlay by default. Both paths remain overridable for CI.
# and builds strictly inside a temporary `/tmp/build_cjcj_runtime_all.*` directory
# that is automatically cleaned up on exit.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:-/tmp/v006_reg_sdk/sdk/cangjie}}"
CJC="${CJC:-${SDK_DIR}/bin/cjc}"
CLANG="${CLANG:-${SDK_DIR}/third_party/llvm/bin/clang}"
OBJDUMP="${OBJDUMP:-${SDK_DIR}/third_party/llvm/bin/llvm-objdump}"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

export CANGJIE_HOME="${CANGJIE_HOME:-${SDK_DIR}}"
export LD_LIBRARY_PATH="${RT_LIB_DIR}:${SDK_DIR}/third_party/llvm/lib:${LD_LIBRARY_PATH:-}"

if [[ ! -x "${OBJDUMP}" ]]; then
    OBJDUMP="objdump"
fi

BUILD_DIR="$(mktemp -d /tmp/build_cjcj_runtime_all.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

run_bin() {
    LD_LIBRARY_PATH="${RT_LIB_DIR}:${LD_LIBRARY_PATH:-}" "$@"
}

echo "==========================================================================="
echo "  cjcj-runtime Unified Stage-B Build & Verification (L0 -> L4 + Stage A)"
echo "==========================================================================="

echo "[1/9] Layer 0a (rt_asm): checking <300 LOC/arch budget & assembling .S..."
x64_lines=$(wc -l < "${ROOT_DIR}/packages/rt_asm/src/x86_64.S")
a64_lines=$(wc -l < "${ROOT_DIR}/packages/rt_asm/src/aarch64.S")
echo "  x86_64.S=${x64_lines} LOC, aarch64.S=${a64_lines} LOC"
if [[ "${x64_lines}" -ge 300 || "${a64_lines}" -ge 300 ]]; then
    echo "ERROR: .S file exceeded 300 LOC budget (${x64_lines}, ${a64_lines})" >&2
    exit 1
fi
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/x86_64.S" -o "${BUILD_DIR}/rt_asm_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/aarch64.S" -o "${BUILD_DIR}/rt_asm_aarch64.o"
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S" -o "${BUILD_DIR}/cpu_gate_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S" -o "${BUILD_DIR}/cpu_gate_aarch64.o"
"${CJC}" -p "${ROOT_DIR}/packages/rt_asm/src" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_asm.a" -O2

echo "[2/9] Layer 0b (rt_sys): compiling zero-libc OS PAL..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_sys/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_sys.a" -O2

echo "[3/9] Layer 1a (rt_mem): compiling raw memory, atomics, intrusive list & locks..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_mem/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_mem.a" -O2

echo "[4/9] Layer 1b (rt_obj): compiling ObjectHeader, TypeInfo, StackMap & EH LSDA..."
"${CJC}" \
    "${ROOT_DIR}/packages/rt_obj/object_header.cj" \
    "${ROOT_DIR}/packages/rt_obj/stackmap.cj" \
    "${ROOT_DIR}/packages/rt_obj/eh_lsda.cj" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_obj.a" -O2

echo "[5/9] Layer 2 (rt_zgc): compiling generational ZGC (wired onto rt_mem)..."
"${CJC}" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_address.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_granule_map.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_page.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_page_table.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_forwarding.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_barrier.cj" \
    "${ROOT_DIR}/packages/rt_zgc/src/z_mark_stack.cj" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_zgc.a" -O2

echo "[6/9] Layer 3 (rt_sched, rt_loader, rt_sync, rt_eh): compiling pure-Cangjie runtime packages..."
c_files=$(find "${ROOT_DIR}/packages/rt_asm" "${ROOT_DIR}/packages/rt_sys" "${ROOT_DIR}/packages/rt_mem" \
    "${ROOT_DIR}/packages/rt_obj" "${ROOT_DIR}/packages/rt_loader" "${ROOT_DIR}/packages/rt_zgc" \
    "${ROOT_DIR}/packages/rt_zgc_cycle" \
    "${ROOT_DIR}/packages/rt_sched" "${ROOT_DIR}/packages/rt_sync" "${ROOT_DIR}/packages/rt_eh" \
    "${ROOT_DIR}/packages/rt_api" "${ROOT_DIR}/packages/rt_diag" -name '*.c' -o -name '*.cpp' | wc -l)
if [[ "${c_files}" -ne 0 ]]; then
    echo "ERROR: expected 0 .c/.cpp files across L0..L4 packages, found ${c_files}" >&2
    exit 1
fi
echo "  Verified 0 .c/.cpp files across ALL L0..L4 runtime packages!"
"${CJC}" -p "${ROOT_DIR}/packages/rt_loader/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_loader.a" -O2
"${CJC}" \
    "${ROOT_DIR}/packages/rt_sched/atomic_prim.cj" \
    "${ROOT_DIR}/packages/rt_sched/work_deque.cj" \
    "${ROOT_DIR}/packages/rt_sched/handshake.cj" \
    "${ROOT_DIR}/packages/rt_sched/cjthread.cj" \
    "${ROOT_DIR}/packages/rt_sched/sched_live.cj" \
    "${ROOT_DIR}/packages/rt_sched/netpoll_live.cj" \
    "${ROOT_DIR}/packages/rt_sched/timer_live.cj" \
    "${ROOT_DIR}/packages/rt_sched/signal_live.cj" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_sched.a" -O2
"${CJC}" -p "${ROOT_DIR}/packages/rt_zgc_cycle/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_zgc_cycle.a" -O2
"${CJC}" -p "${ROOT_DIR}/packages/rt_sync/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_sync.a" -O2
"${CJC}" -p "${ROOT_DIR}/packages/rt_eh/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_eh.a" -O2

echo "[7/9] Stage A (rt_wasm): compiling Wasm32 self-hosted allocator & Mark-Sweep GC..."
"${CJC}" \
    --freestanding \
    "${ROOT_DIR}/packages/rt_wasm/wasm_heap.cj" \
    "${ROOT_DIR}/packages/rt_wasm/wasm_roots.cj" \
    "${ROOT_DIR}/packages/rt_wasm/wasm_gc.cj" \
    "${ROOT_DIR}/packages/rt_wasm/wasm_runtime.cj" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_wasm.a" -O2

echo "[8/9] Layer 4 (rt_api): compiling ZRuntimeCallbacks & CJCJ_MCC_*/CJCJ_MRT_* API..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_api/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_api.a" -O2

echo "[8a/9] Layer 5 (rt_diag): compiling pure-Cangjie heap dump and CPU profile state..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_diag/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib -o "${BUILD_DIR}/librt_diag.a" -O2

echo "[8b/9] Zero-Allocation Disassembly Audit across all 12 native runtime archives..."
python3 - "${OBJDUMP}" "${BUILD_DIR}" <<'PYEOF'
import re, subprocess, sys

objdump = sys.argv[1]
build_dir = sys.argv[2]

checks = [
    ("librt_asm.a",    "_CN6rt_asm",    True),
    ("librt_sys.a",    "_CN6rt_sys",    True),
    ("librt_mem.a",    "_CN6rt_mem",    True),
    ("librt_obj.a",    "_CN6rt_obj",    True),
    ("librt_loader.a", "_CN9rt_loader", True),
    ("librt_zgc.a",    "_CN6rt_zgc",    True),
    ("librt_zgc_cycle.a", "_CN12rt_zgc_cycle", True),
    ("librt_sched.a",  "_CN8rt_sched",  True),
    ("librt_sync.a",   "_CN7rt_sync",   True),
    ("librt_eh.a",     "_CN5rt_eh",     True),
    ("librt_api.a",    "_CN6rt_api",    True),
    ("librt_diag.a",   "_CN7rt_diag",   True),
]

# Exact documented retained-stub and generic-code exceptions. The rt_asm
# entries are the four deliberate `.S` boundaries; migrated leaf primitives
# must not appear here.
# - `rt_asm` stack-pivot / context-swap / safepoint trampoline intentionally enter
#   `CJ_MCC_C2NStubNoFP` under host `v0.0.6` runtime so stack switching is GC-safe.
# - `rt_mem` unspecialized generic `RawPtr<T>.read`/`readAt` polymorphic fallback
#   bodies (`IG_E`) are never called (`@Frozen` monomorphizes all call sites; PR-2).
# - `rt_sched` `handshakeOpExecuteOn` invokes an indirect `CFunc` closure pointer
#   (`ApplyImpl.cj:196-200` emits `CJ_MCC_C2NStub` until PR-1 `@FastNative CFunc`).
allowed_relocs = {
    ("librt_asm.a", "_CN6rt_asm10asmCtxInitHPRNY_12CjContextX64EmFCumEm", "CJ_MCC_C2NStubNoFP"),
    ("librt_asm.a", "_CN6rt_asm10asmCtxSwapHPRNY_12CjContextX64EY2_", "CJ_MCC_C2NStubNoFP"),
    ("librt_asm.a", "_CN6rt_asm10asmCtxSwapHPRNY_12CjContextX64EY2_", "CJ_MCC_C2NStub"),
    ("librt_asm.a", "_CN6rt_asm17asmStackPivotCallHmFCmmmEmm", "CJ_MCC_C2NStubNoFP"),
    ("librt_asm.a", "_CN6rt_asm17asmStackPivotCallHmFCmmmEmm", "CJ_MCC_C2NStub"),
    ("librt_asm.a", "_CN6rt_asm23asmTriggerSafepointPollHv", "CJ_MCC_C2NStubNoFP"),
    ("librt_asm.a", "_CN6rt_asm23asmTriggerSafepointPollHv", "CJ_MCC_C2NStub"),
    ("librt_mem.a", "_CN6rt_mem6RawPtrIG_E4readHv", "CJ_MCC_New"),
    ("librt_mem.a", "_CN6rt_mem6RawPtrIG_E6readAtHl", "CJ_MCC_New"),
    ("librt_sched.a", "_CN8rt_sched20handshakeOpExecuteOnHPRNY_18HandshakeOperationEPRNY_22HandshakeTargetMutatorEY5_m", "CJ_MCC_C2NStub"),
}

bad_base = ("CJ_MCC_New", "CreateOverflowException", "CJ_MCC_ThrowException", "CJ_MCC_C2NStubNoFP", "CJ_MCC_C2NStub", "malloc")
failed = False

for lib, prefix, strict_arith in checks:
    bad = bad_base + (("CreateArithmeticException",) if strict_arith else ())
    out = subprocess.check_output([objdump, "-dr", f"{build_dir}/{lib}"], text=True, errors="replace")
    cur = ""
    hits = []
    waived = 0
    for line in out.splitlines():
        m = re.match(r"^[0-9a-f]+ <([^>]+)>:", line)
        if m:
            cur = m.group(1)
            continue
        if "R_X86_64_" in line and cur.startswith(prefix):
            for pat in bad:
                if re.search(rf"(?<![A-Za-z0-9_]){re.escape(pat)}", line):
                    if (lib, cur, pat) in allowed_relocs:
                        waived += 1
                    else:
                        hits.append(f"{cur} -> {line.strip()}")
                    break
    extra = f" (documented_stub_or_generic_waived={waived})" if waived else ""
    print(f"  {lib:15s} ({prefix}*): forbidden_relocs={len(hits)}{extra}")
    if hits:
        failed = True
        for h in hits[:15]:
            print(f"    ERROR: {h}", file=sys.stderr)

if failed:
    sys.exit(1)

# Pure-Cangjie ABI Export Hygiene Guard:
# Verify ZERO non-bootstrap @C CJCJ_MCC_*/CJCJ_MRT_* wrappers across all native
# runtime archives (only CJCJ_MRT_CjRuntimeInit/Fini are allowed on the cjstart
# C-bootstrap boundary) and verify all 14 canonical _CN6rt_obj* exports exist.
allowed_c_bootstrap = {"CJCJ_MRT_CjRuntimeInit", "CJCJ_MRT_CjRuntimeFini"}
extra_c_wrappers = []
for lib, _, _ in checks:
    nm_out = subprocess.check_output(["nm", "--defined-only", "-g", f"{build_dir}/{lib}"], text=True)
    for line in nm_out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] == "T":
            sym = parts[2]
            if (sym.startswith("CJCJ_MCC_") or sym.startswith("CJCJ_MRT_")) and sym not in allowed_c_bootstrap:
                extra_c_wrappers.append(f"{lib}:{sym}")
if extra_c_wrappers:
    print(f"ERROR: non-bootstrap @C wrappers found: {extra_c_wrappers}", file=sys.stderr)
    sys.exit(1)

expected_rt_obj = [
    "_CN6rt_obj16rtObjGetObjClassHPu",
    "_CN6rt_obj18rtObjGetTypeForAnyHPu",
    "_CN6rt_obj16rtObjGetTypeNameHPu",
    "_CN6rt_obj16rtObjIsInterfaceHPu",
    "_CN6rt_obj12rtObjIsClassHPu",
    "_CN6rt_obj13rtObjIsStructHPu",
    "_CN6rt_obj16rtObjIsPrimitiveHPu",
    "_CN6rt_obj14rtObjIsGenericHPu",
    "_CN6rt_obj11rtObjIsEnumHPu",
    "_CN6rt_obj15rtObjIsFunctionHPu",
    "_CN6rt_obj12rtObjIsTupleHPu",
    "_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu",
    "_CN6rt_obj16rtObjGetTypeArgsHPu",
    "_CN6rt_obj21rtObjGetSuperTypeInfoHPu",
    "_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu",
    "_CN6rt_obj35rtObjGetNumOfFunctionSignatureTypesHPu",
    "_CN6rt_obj30rtObjGetFunctionSignatureTypesHPu",
]
rt_obj_syms = set(
    line.split()[2]
    for line in subprocess.check_output(["nm", "--defined-only", "-g", f"{build_dir}/librt_obj.a"], text=True).splitlines()
    if len(line.split()) >= 3 and line.split()[1] == "T"
)
missing_rt_obj = [s for s in expected_rt_obj if s not in rt_obj_syms]
if missing_rt_obj:
    print(f"ERROR: missing canonical pure-Cangjie rt_obj exports: {missing_rt_obj}", file=sys.stderr)
    sys.exit(1)
print(f"  Pure-Cangjie ABI guard: non_bootstrap_@C_wrappers=0, canonical_rt_obj_exports={len(expected_rt_obj)}/{len(expected_rt_obj)}")
PYEOF

echo "[9/9] Linking & running ALL 12 package test suites + L0->L5 E2E test..."

echo "  --- (a) L0/L1 substrate test (rt_asm + rt_sys + rt_mem) ---"
"${CJC}" "${ROOT_DIR}/packages/rt_mem/tests/l0_l1_substrate_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/l0_l1_substrate_test" -O2
run_bin "${BUILD_DIR}/l0_l1_substrate_test"

echo "  --- (b) L1b rt_obj test ---"
"${CJC}" \
    "${ROOT_DIR}/packages/rt_obj/object_header.cj" \
    "${ROOT_DIR}/packages/rt_obj/stackmap.cj" \
    "${ROOT_DIR}/packages/rt_obj/eh_lsda.cj" \
    "${ROOT_DIR}/packages/rt_obj/rt_obj_test.cj" \
    -latomic -o "${BUILD_DIR}/rt_obj_test" -O2
run_bin "${BUILD_DIR}/rt_obj_test"

echo "  --- (c) L2 rt_zgc test ---"
"${CJC}" --test -Woff unused \
    --import-path "${BUILD_DIR}" \
    -p "${ROOT_DIR}/packages/rt_zgc/src" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_zgc_test" -O2
run_bin "${BUILD_DIR}/rt_zgc_test"

echo "  --- (c2) L2b rt_zgc_cycle full registered suite ---"
CJCJ_SDK_DIR="${SDK_DIR}" bash "${ROOT_DIR}/packages/rt_zgc_cycle/tests/run_tests.sh"

echo "  --- (d) L3 rt_sched test ---"
"${CJC}" "${ROOT_DIR}/packages/rt_sched/tests/rt_sched_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_sched.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_sched_test" -O2
run_bin "${BUILD_DIR}/rt_sched_test"

echo "  --- (e) Stage A rt_wasm test ---"
if [[ -n "${CANGJIE_RUNTIME_ROOT:-}" ]]; then
    for name in wasm_heap wasm_roots wasm_gc wasm_runtime; do
        cmp -s "${ROOT_DIR}/packages/rt_wasm/${name}.cj" \
            "${CANGJIE_RUNTIME_ROOT}/runtime/src/wasm/selfhost/${name}.cj" \
            || { echo "ERROR: rt_wasm parity drift in ${name}.cj" >&2; exit 1; }
    done
fi
CJC_SDK_DIR="${SDK_DIR}" WASI_SDK_DIR="${WASI_SDK_DIR:-/tmp/wavec/sdk}" \
    bash "${ROOT_DIR}/packages/rt_wasm/tests/run_wasm32_test.sh"

echo "  --- (f) L4 rt_api end-to-end L0->L1->L2->L3->L4 integration test ---"
"${CJC}" "${ROOT_DIR}/packages/rt_api/tests/rt_api_e2e_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_api.a" \
    "${BUILD_DIR}/librt_sched.a" \
    "${BUILD_DIR}/librt_zgc.a" \
    "${BUILD_DIR}/librt_obj.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -latomic -o "${BUILD_DIR}/rt_api_e2e_test" -O2
run_bin "${BUILD_DIR}/rt_api_e2e_test"

echo "  --- (g) L1c rt_loader test (ELF64/CJFileHeaderV2/MFuncDesc/TypeInfo) ---"
# This test mutates synthetic metadata through raw address helpers. Keep the
# ABI oracle unoptimized; the stage2 compiler otherwise treats those
# address-based reads as invariant and folds valid conformance cases.
"${CJC}" "${ROOT_DIR}/packages/rt_loader/tests/rt_loader_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_loader.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_loader_test" -O0
run_bin "${BUILD_DIR}/rt_loader_test"

echo "  --- (h) L3b rt_sync test (futex Mutex/Future/Monitor/MultiConditionMonitor) ---"
"${CJC}" "${ROOT_DIR}/packages/rt_sync/tests/rt_sync_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_sync.a" \
    "${BUILD_DIR}/librt_sched.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_sync_test" -O2
run_bin "${BUILD_DIR}/rt_sync_test"

echo "  --- (i) L3c rt_eh test (live FP stack unwind, ExceptionWrapper, Safepoint page/SIGSEGV) ---"
# Preserve the managed call chain for the live frame-unwind oracle; the runtime
# archives remain optimized, while this test must retain its named frames.
"${CJC}" "${ROOT_DIR}/packages/rt_eh/tests/rt_eh_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_eh.a" \
    "${BUILD_DIR}/librt_loader.a" \
    "${BUILD_DIR}/librt_obj.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -latomic -o "${BUILD_DIR}/rt_eh_test" -O0
run_bin "${BUILD_DIR}/rt_eh_test"

echo "  --- (j) L5 rt_diag test (pure-Cangjie diagnostic state machine) ---"
"${CJC}" "${ROOT_DIR}/packages/rt_diag/src/diag.cj" \
    "${ROOT_DIR}/packages/rt_diag/tests/rt_diag_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_diag_test" -O2
run_bin "${BUILD_DIR}/rt_diag_test"

echo "==========================================================================="
echo "  ALL 12 cjcj-runtime PACKAGES + L0->L5 E2E INTEGRATION VERIFIED GREEN!"
echo "==========================================================================="
