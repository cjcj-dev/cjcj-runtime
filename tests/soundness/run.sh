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
cmake -S "$build/src" -B "$build/out" -DCANGJIE_HOME="$sdk" -DCJCJ_TARGET_PLATFORM=linux-x64
cmake --build "$build/out" --target cjcj-runtime-merged --parallel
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
exit "$failed"
