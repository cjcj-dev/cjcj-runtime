#!/usr/bin/env bash
# Check the production stubs and their bindings, then link a freestanding
# harness against the same assembly with mock runtime callees.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CANGJIE_HOME:-/root/cj_build/stage2_cjcj_consolidated}"
CJC="${SDK_DIR}/bin/cjc"
CLANG="${SDK_DIR}/third_party/llvm/bin/clang"
LLVM_NM="${SDK_DIR}/third_party/llvm/bin/llvm-nm"
LD="${LD:-ld}"
ASM_DIR="${ROOT_DIR}/packages/rt_asm/src/asm"
TEST_DIR="${ROOT_DIR}/packages/rt_asm/tests"

export CANGJIE_HOME="${SDK_DIR}"
export LD_LIBRARY_PATH="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative:${SDK_DIR}/third_party/llvm/lib:${LD_LIBRARY_PATH:-}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rt_asm_verify.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "==========================================================================="
echo "  Track A1 (rt_asm) Linux x86_64 & AArch64 Stub Verification"
echo "==========================================================================="

# 1. Zero C/C++/header guard & N2CStub MRT_SetNativeStackPin guard
bad_c_files=$(find "${ROOT_DIR}/packages/rt_asm" \( -name '*.c' -o -name '*.cpp' -o -name '*.cc' -o -name '*.h' -o -name '*.hpp' \) | wc -l)
if [[ "${bad_c_files}" -ne 0 ]]; then
    echo "FAIL: found ${bad_c_files} .c/.cpp/.h/.hpp files under packages/rt_asm/" >&2
    exit 1
fi
if /usr/bin/grep -rn "MRT_SetStackGrow" "${ASM_DIR}"/*.cj; then
    echo "FAIL: forbidden MRT_SetStackGrow reference in packages/rt_asm/src/asm/*.cj (must use MRT_SetNativeStackPin)" >&2
    exit 1
fi
echo "[1/6] Zero .c/.cpp/.h/.hpp files & zero MRT_SetStackGrow in packages/rt_asm/: PASS (count=0)"

# 2. Compile both architectures with the production layout and bindings.
for arch in x86_64 aarch64; do
    platform="linux-$arch"
    if [[ $arch == x86_64 ]]; then platform=linux-x64; fi
    build="$TMP_DIR/$arch"
    cmake -S "$ROOT_DIR" -B "$build" -DCJCJ_TARGET_PLATFORM="$platform" \
        -DCJCJ_COMPILE_ONLY=ON -DCANGJIE_HOME="$SDK_DIR" >/dev/null
    cmake --build "$build" --parallel --target cjcj-runtime-objects >/dev/null
    cp "$build/target/$arch.o" "$TMP_DIR/"
    # The harness supplies the public throw stub's callee, while production
    # binds CJ_MCC_ThrowException directly to cjcj_throw during ld -r.
    { grep -oE '([.]L|C2RStub [[:alnum:]_]+, |A64CallRt )MCC_[[:alnum:]_]+' "$ASM_DIR/rt_stubs_$arch.cj"
      sed -nE 's/^ *C2RStubs [01], //p' "$ASM_DIR/rt_stubs_$arch.cj" | tr -d ' ' | tr ',' '\n' | sed 's/^/MCC_/'; } |
        sed -E 's/^(.*[ L])?(MCC_[[:alnum:]_]+)$/module asm ".set .L\2, \2"/' | sort -u > "$build/mock.ll"
    bash "$ROOT_DIR/scripts/build_asm.sh" "$arch" "rt_stubs_$arch" \
        "$TMP_DIR/rt_stubs_$arch.o" -DLAYOUT=ON -DBINDINGS="$build/mock.ll"
done
echo "[2/6] Compiled Linux x86_64 and AArch64 globalAsm units"

# 3. Verify defined symbols on BOTH x86_64 and aarch64
REQUIRED_COMMON=(
    CJ_MCC_C2NStub CJ_MCC_N2CStub CJ_MCC_I2NStub CJ_MCC_I2NStubEnd
    ExecuteCangjieStub InitCJLibraryStub ResolveCycleRefStub
    ApplyCangjieMethodStub ApplyCangjieMethodStubFloat32 ApplyCangjieMethodStubFloat64
    CJ_MCC_HandleSafepoint CJ_MCC_HandleReturnSafepoint CJ_MCC_StackGrowStub
    CJ_MCC_ExclusiveScope ExecuteExclusiveCangjieStub RestoreContextForEH
    CJ_MCC_PackageInitBegin CJ_MCC_PackageInitComplete CJ_MCC_PackageInitFail CJ_MCC_PackageInitAbort
    CJ_MCC_NewObject CJ_MCC_NewWeakRefObject CJ_MCC_NewObjArray CJ_MCC_NewArray
    CJ_MCC_NewArray8 CJ_MCC_NewArray16 CJ_MCC_NewArray32 CJ_MCC_NewArray64 CJ_MCC_NewArrayGeneric
    CJ_MCC_NewPinnedObject CJ_MCC_NewAndInitEnumTupleObject CJ_MCC_InvokeGC
    CJ_MCC_ReferenceInvokeFinalize CJ_MCC_ReferenceWaitPending CJ_MCC_OnFinalizerCreated CJ_MCC_SetReferenceMethods
    CJ_MCC_FillInStackTrace CJ_MCC_FillInStackTraceImpl CJ_MCC_StringDedupCanonical CJ_MCC_StringDedupCanonicalImpl
    CJ_MCC_DecodeStackTrace CJ_MCC_GetAllThreadSnapshot CJ_MCC_GetCurrentThreadSnapshot CJ_MCC_AcquireRawData
    CJ_MCC_FutureWait CJ_MCC_MutexLock CJ_MCC_MutexLockSlowPath CJ_MCC_MonitorWait
    CJ_MCC_MultiConditionMonitorWait CJ_MRT_Sleep CJ_MRT_ThreadWait CJ_MRT_ThreadResumeAndWait CJ_MRT_ThreadReady
    CJ_MCC_NewCJThread CJ_MCC_NewCJThreadNoReturn
    CJ_MCC_ApplyCJInstanceMethod CJ_MCC_ApplyCJStaticMethod
    CJ_MCC_ApplyCJGenericInstanceMethod CJ_MCC_ApplyCJGenericStaticMethod
    CJ_MCC_GetMethodAnnotations CJ_MCC_GetInstanceFieldAnnotations CJ_MCC_GetStaticFieldAnnotations
    CJ_MCC_GetParameterAnnotations CJ_MCC_GetTypeInfoAnnotations
    CJ_MCC_GetInstanceFieldValue CJ_MCC_GetStaticFieldValue CJ_MCC_DumpCJHeapData CJ_MCC_GetAssociatedValues
    CJ_MCC_StartLocalRegion CJ_MCC_EndLocalRegion
    CJ_MCC_NewLocalObject CJ_MCC_NewLocalFinalizer CJ_MCC_NewLocalArray CJ_MCC_NewLocalObjArray
    CJ_MCC_NewLocalArray8 CJ_MCC_NewLocalArray16 CJ_MCC_NewLocalArray32 CJ_MCC_NewLocalArray64
    CJ_MCC_NewLocalGenericObject CJ_MCC_NewLocalGenericArray CJ_MCC_NewLocalWeakRefObject
    CJ_MCC_AddLocalFinalizer CJ_MCC_RemoveLocalFinalizer
    CJ_MCC_ThrowException CJ_MCC_ThrowStackOverflowError CJ_MCC_LoadPackage CJ_MCC_GetSubPackages
    CJ_MCC_StartCpuProfiling CJ_MCC_StopCpuProfiling CJ_MRT_PreInitializePackage
    Syscall3 Syscall6
    unwindPCForC2NStubStart unwindPCForC2NStub unwindPCForC2NStubEnd
    unwindPCForC2NFailureStart unwindPCForC2NFailureEnd unwindPCForN2CStub
    unwindPCForC2RStubStart unwindPCForC2RStubEnd
    unwindPCForSafepointHandlerStubStart unwindPCForSafepointHandlerStub unwindPCForSafepointHandlerStubEnd
    unwindPCForReturnSafepointHandlerStubStart unwindPCForReturnSafepointHandlerStub unwindPCForReturnSafepointHandlerStubEnd
    unwindPCForStackGrowStubStart unwindPCForStackGrowStub unwindPCForStackGrowStubEnd
    unwindPCForExclusiveStubStart unwindPCForExclusiveStub unwindPCForExclusiveStubEnd unwindPCForExclusiveStubFull
    CJThreadMcall CJThreadMcallNosave CJThreadExecute CJThreadContextInit CJThreadContextGet CJThreadContextSet
    CJ_CJThreadMcall CJ_CJThreadMcallNosave CJ_CJThreadExecute CJ_CJThreadContextInit CJ_CJThreadContextGet CJ_CJThreadContextSet
)

"${LLVM_NM}" --defined-only -g --format=just-symbols "${TMP_DIR}/rt_stubs_x86_64.o" "${TMP_DIR}/x86_64.o" | /usr/bin/grep -v '^$' | /usr/bin/grep -v '\.o:$' | sort -u > "${TMP_DIR}/x64_all.syms"
"${LLVM_NM}" --defined-only -g --format=just-symbols "${TMP_DIR}/rt_stubs_aarch64.o" "${TMP_DIR}/aarch64.o" | /usr/bin/grep -v '^$' | /usr/bin/grep -v '\.o:$' | sort -u > "${TMP_DIR}/a64_all.syms"

for sym in "${REQUIRED_COMMON[@]}"; do
    /usr/bin/grep -qx "${sym}" "${TMP_DIR}/x64_all.syms" || { echo "FAIL: missing x86_64 symbol ${sym}" >&2; exit 1; }
    /usr/bin/grep -qx "${sym}" "${TMP_DIR}/a64_all.syms" || { echo "FAIL: missing aarch64 symbol ${sym}" >&2; exit 1; }
done
/usr/bin/grep -qx "CJ_MCC_C2NStubNoFP" "${TMP_DIR}/x64_all.syms" || { echo "FAIL: missing x86_64 CJ_MCC_C2NStubNoFP" >&2; exit 1; }
/usr/bin/grep -qx "CJ_SchedulePreemptCheckStub" "${TMP_DIR}/a64_all.syms" || { echo "FAIL: missing aarch64 CJ_SchedulePreemptCheckStub" >&2; exit 1; }

x64_stub_cnt=$("${LLVM_NM}" --defined-only -g --format=just-symbols "${TMP_DIR}/rt_stubs_x86_64.o" | /usr/bin/grep -c '.')
a64_stub_cnt=$("${LLVM_NM}" --defined-only -g --format=just-symbols "${TMP_DIR}/rt_stubs_aarch64.o" | /usr/bin/grep -c '.')
echo "[3/6] Symbol parity check: PASS (rt_stubs_x86_64.o=${x64_stub_cnt}, rt_stubs_aarch64.o=${a64_stub_cnt}, common_checked=${#REQUIRED_COMMON[@]})"

# 4. Verify every direct Cangjie target against the actual package definitions.
for arch in x86_64 aarch64; do
    target="$TMP_DIR/$arch/target"
    "$LLVM_NM" -uj "$target/rt_stubs_$arch.o" | grep '^_CN' | sort -u > "$target/references"
    "$LLVM_NM" --defined-only -gj "$target"/librt_*.a | sort -u > "$target/definitions"
    comm -23 "$target/references" "$target/definitions" > "$target/missing"
    if [[ ! -s "$target/references" || -s "$target/missing" ]]; then
        echo "FAIL: unresolved Cangjie targets on $arch" >&2
        cat "$target/missing" >&2
        exit 1
    fi
done
diff -u "$TMP_DIR/x86_64/target/references" "$TMP_DIR/aarch64/target/references"
echo "[4/6] Direct pure-Cangjie targets verified on both architectures"

# 5. Build & run live freestanding x86_64 verification binary (11 probes)
"${CJC}" --freestanding -O2 --target=x86_64-unknown-linux-gnu \
    "${TEST_DIR}/rt_stubs_test.cj" --output-type=staticlib -o "${TMP_DIR}/librt_stubs_test.a"
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${TEST_DIR}/rt_stubs_test_harness.S" -o "${TMP_DIR}/rt_stubs_test_harness.o"
"${LD}" -static -z noexecstack \
    "${TMP_DIR}/rt_stubs_test_harness.o" \
    "${TMP_DIR}/librt_stubs_test.a" \
    "${TMP_DIR}/rt_stubs_x86_64.o" \
    "${TMP_DIR}/x86_64.o" \
    -o "${TMP_DIR}/rt_stubs_live_test"

set +e
"${TMP_DIR}/rt_stubs_live_test"
live_rc=$?
set -e
if [[ "${live_rc}" -ne 0 ]]; then
    echo "FAIL: live x86_64 stub verification exited with code ${live_rc}" >&2
    exit 1
fi
echo "[5/6] Live freestanding x86_64 execution (11/11 stub suites): PASS (rc=0)"

# 6. Surgical Red-to-Green (R2G) verification
# 6a. Assembly-time layout guard R2G: corrupt rbx offset -16 -> -24
sed 's/StubPush rbx, -16/StubPush rbx, -24/' "${ASM_DIR}/rt_stubs_x86_64.cj" > "${TMP_DIR}/bad_layout.cj"
if bash "$ROOT_DIR/scripts/build_asm.sh" x86_64 "$TMP_DIR/bad_layout.cj" "$TMP_DIR/bad_layout.o" \
    -DLAYOUT=ON -DBINDINGS="$TMP_DIR/x86_64/mock.ll" 2>"${TMP_DIR}/bad_layout.err"; then
    echo "FAIL: R2G layout guard did NOT fail RED on corrupted GPR offset!" >&2
    exit 1
fi
/usr/bin/grep -Fq "stub GPR offset mismatch" "${TMP_DIR}/bad_layout.err" || {
    echo "FAIL: R2G layout guard failed with unexpected message" >&2; cat "${TMP_DIR}/bad_layout.err" >&2; exit 1;
}

# 6b. Live execution R2G: corrupt CalleeSavedRegistersStub %rbx restore (read -32 instead of -40)
python3 - "${ASM_DIR}/rt_stubs_x86_64.cj" "${TMP_DIR}/bad_callee.cj" <<'PYEOF'
import sys
src = open(sys.argv[1]).read()
start = src.index(".macro CalleeSavedRegistersStub")
end = src.index(".endm", start)
needle = "movq    -40(%rbp), %rbx"
assert src.count(needle, start, end) == 1
mutated = src[start:end].replace(needle, "movq    -32(%rbp), %rbx")
open(sys.argv[2], "w").write(src[:start] + mutated + src[end:])
PYEOF
bash "$ROOT_DIR/scripts/build_asm.sh" x86_64 "$TMP_DIR/bad_callee.cj" "$TMP_DIR/bad_callee.o" \
    -DLAYOUT=ON -DBINDINGS="$TMP_DIR/x86_64/mock.ll"
"${LD}" -static -z noexecstack \
    "${TMP_DIR}/rt_stubs_test_harness.o" \
    "${TMP_DIR}/librt_stubs_test.a" \
    "${TMP_DIR}/bad_callee.o" \
    "${TMP_DIR}/x86_64.o" \
    -o "${TMP_DIR}/rt_stubs_r2g_red"
set +e
"${TMP_DIR}/rt_stubs_r2g_red"
r2g_rc=$?
set -e
# Expect exit code (1000 + 2) mod 256 = 234 (probe 1, bit 1 = %rbx mismatch)!
expected_r2g_rc=$(( (1000 + 2) % 256 ))
if [[ "${r2g_rc}" -ne "${expected_r2g_rc}" ]]; then
    echo "FAIL: R2G live mutation expected rc=${expected_r2g_rc} (suite 1 %rbx mismatch), got rc=${r2g_rc}" >&2
    exit 1
fi
echo "[6/6] Surgical Red-to-Green checks: PASS (layout_guard=RED, callee_rbx_mutation=RED[rc=${r2g_rc}], real=GREEN[rc=0])"

echo "==========================================================================="
echo "  Track A1 (rt_asm) Verification: ALL PASS"
echo "==========================================================================="
