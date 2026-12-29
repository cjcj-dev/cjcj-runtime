#!/usr/bin/env bash
# Compile and run each standalone Linux test with the same SDK.
set -euo pipefail
: "${CANGJIE_HOME:?Set CANGJIE_HOME to the SDK containing the runtime under test}"
target="linux_$(uname -m)_cjnative"
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/$target:$CANGJIE_HOME/lib/$target:$CANGJIE_HOME/third_party/llvm/lib"
tests="$(cd "$(dirname "$0")" && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT

"$CANGJIE_HOME/bin/cjc" "${1:--O0}" --output-type=dylib "$tests/fixtures/broken.cj" -o "$build/libbroken.so"
export LD_LIBRARY_PATH="$build:$LD_LIBRARY_PATH"

echo "== startup heap bounds"
"$CANGJIE_HOME/bin/cjc" "${1:--O0}" "$tests/fixtures/heap_size.cj" -o "$build/heap_size"
for size in 2MB 4MB 64MB; do
    expected=6291456
    if [[ "$size" == 64MB ]]; then expected=67108864; fi
    actual="$(cjHeapSize="$size" timeout 10 "$build/heap_size")"
    echo "$size -> $actual"
    [[ "$actual" == "$expected" ]]
done

for source in "$tests"/*.cj; do
    name="$(basename "$source" .cj)"
    echo "== $name"
    "$CANGJIE_HOME/bin/cjc" "${1:--O0}" "$source" -o "$build/$name"
    timeout 30 "$build/$name"
    if [[ "$name" == "runtime_telemetry" ]]; then
        echo "== $name (CJCJ_SCHED_MODE=carrier ignored -> M:N enforced)"
        CJCJ_SCHED_MODE=carrier cjProcessorNum=2 timeout 30 "$build/$name"
    fi
done
