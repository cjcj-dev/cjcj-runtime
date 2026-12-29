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
cmake -S "$build/src" -B "$build/out" -DCANGJIE_HOME="$sdk" -DCJCJ_TARGET_PLATFORM=linux-x64
cmake --build "$build/out" --target cjcj-runtime-merged --parallel
# Give each case a fresh process and a fresh scheduler.
failed=0
for name in workerCap idleHandoff boundCarriers detachedCompletion callbackReap handleRecycle stripeFlush stripeRollover; do
    "$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main="$name" \
        -Wl,--wrap=calloc,--wrap=free "$build/out/target/cjcj-runtime-merged.o" -lpthread -ldl -o "$build/checks"
    if timeout 10 "$build/checks"; then
        echo "PASS $name"
    else
        echo "FAIL $name ($?)"
        failed=1
    fi
done
exit "$failed"
