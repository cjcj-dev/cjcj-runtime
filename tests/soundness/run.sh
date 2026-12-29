#!/usr/bin/env bash
# Run package-private checks against the normal freestanding Linux LTO build.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
mkdir "$build/src"
cp -R "$root"/{CMakeLists.txt,cmake,packages,scripts,src} "$build/src/"
cp "$root/tests/soundness/scheduler.cj" "$build/src/packages/rt_sched/"
cp "$root/tests/soundness/checks.cj" "$build/src/packages/rt_api/src/"
cp "$root/tests/soundness/lifecycle.cj" "$build/src/packages/rt_api/src/"
cp "$root/tests/soundness/close.cj" "$build/src/packages/rt_net/src/"
cp "$root/tests/soundness/spinner.cj" "$build/src/packages/rt_sync/src/"
python3 "$root/tests/soundness/layout.py" "$build/src/packages"
# All platform N2CStub implementations must pin via MRT_SetNativeStackPin,
# never MRT_SetStackGrow (which disables stable-stack growth inside @C callbacks).
python3 - "$root/packages/rt_asm/src/asm" <<'PY'
from pathlib import Path
import re, sys

asm_dir = Path(sys.argv[1])
n2c_files = 0
for p in sorted(asm_dir.glob("*.cj")):
    text = p.read_text()
    if "MRT_SetStackGrow" in text:
        sys.exit(f"FAIL n2cStackPinGuard: forbidden MRT_SetStackGrow reference in {p.name}")
    if "CJ_MCC_N2CStub" in text:
        n2c_files += 1
        pins = len(re.findall(r"\b_?MRT_SetNativeStackPin\b", text))
        if pins < 2:
            sys.exit(f"FAIL n2cStackPinGuard: {p.name} has {pins} MRT_SetNativeStackPin calls (need >= 2)")
if n2c_files < 5:
    sys.exit(f"FAIL n2cStackPinGuard: expected >= 5 N2CStub asm files, found {n2c_files}")
print(f"PASS n2cStackPinGuard ({n2c_files} asm targets)")
PY
cmake -S "$build/src" -B "$build/out" -DCANGJIE_HOME="$sdk" -DCJCJ_TARGET_PLATFORM=linux-x64 \
    -DCJCJ_LINK_OPTIONS="-Wl,--wrap=calloc,--wrap=free"
cmake --build "$build/out" --target cjcj-runtime-merged cjcj-runtime-artifacts --parallel
"$sdk/third_party/llvm/bin/llvm-dis" "$build/out/target/runtime.prelink.bc" -o - |
    python3 "$root/tests/soundness/aliases.py"
# Give each case a fresh process and a fresh scheduler.
failed=0
for name in heapLayout threadLayout schedulerLayout \
    schedulerStorage retireProbe twoSearchers remoteRetry deadlineReset expiredDeadline \
    burstBoundary burstRollback batchFairness freeSplice recvWindow zeroTimeoutReady spinnerWake \
    threadStateAbi shutdownRace closeRace workerCap idleHandoff \
    boundCarriers detachedCompletion lostWakeup batchWakeLimit callbackReap \
    handleRecycle readRefRanges stripeFlush stripeRollover carrierPermits schedulerClock; do
    "$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main="$name" \
        -Wl,--wrap=calloc,--wrap=free "$build/out/target/cjcj-runtime-merged.o" -lpthread -ldl -o "$build/checks"
    if timeout 10 "$build/checks"; then
        echo "PASS $name"
    else
        rc=$?
        echo "FAIL $name ($rc)"
        # Do not run the runtime with a known corrupt layout.
        if [[ "$name" == heapLayout || "$name" == threadLayout || "$name" == schedulerLayout ]]; then
            grep -F "return ${rc}i32" "$build/src/packages/rt_zgc_cycle/src/layout.cj" \
                "$build/src/packages/rt_zgc_cycle/src/z_roots_live.cj" || true
            exit 1
        fi
        failed=1
    fi
done
# Live managed test: @C callback (CJ_MCC_N2CStub) growing >32 KiB on a 16 KiB M:N stack.
"$sdk/bin/cjc" "$root/tests/soundness/n2c_stack_grow.cj" -O2 \
    -L "$build/out/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/lib/linux_x86_64_cjnative" \
    -o "$build/n2c_stack_grow"
if CJCJ_COSTACK_KB=16 LD_LIBRARY_PATH="$build/out/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 10 "$build/n2c_stack_grow"; then
    echo "PASS n2cStackGrow"
else
    rc=$?
    echo "FAIL n2cStackGrow ($rc)"
    failed=1
fi
exit "$failed"
