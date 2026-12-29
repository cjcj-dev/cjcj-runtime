#!/usr/bin/env bash
# Positive-control & regression check for CJCJ_GC_STRESS=1 and CJCJ_POISON_SLAB=1.
set -euo pipefail
: "${CANGJIE_HOME:?Set CANGJIE_HOME to the Cangjie SDK}"
target="linux_$(uname -m)_cjnative"
sdk_runtime="$CANGJIE_HOME/runtime/lib/$target"
runtime="${1:-$sdk_runtime}"
test -f "$runtime/libcangjie-runtime.so"
tests="$(cd "$(dirname "$0")" && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT

"$CANGJIE_HOME/bin/cjc" -O2 "$tests/fixtures/gc_stress_poison.cj" -o "$build/gc_stress_poison"
export LD_LIBRARY_PATH="$runtime:$sdk_runtime:$CANGJIE_HOME/lib/$target:$CANGJIE_HOME/third_party/llvm/lib"

base_out="$(CJCJ_GC_STRESS=0 CJCJ_POISON_SLAB=0 cjHeapSize=64MB timeout 30 "$build/gc_stress_poison")"
stress_out="$(CJCJ_GC_STRESS=1 CJCJ_POISON_SLAB=1 cjHeapSize=64MB timeout 30 "$build/gc_stress_poison")"
echo "baseline: $base_out"
echo "stress+poison: $stress_out"

base_gc="$(echo "$base_out" | sed -n 's/.*total_gc=\([0-9]*\).*/\1/p')"
stress_gc="$(echo "$stress_out" | sed -n 's/.*total_gc=\([0-9]*\).*/\1/p')"
if [[ -z "$base_gc" || -z "$stress_gc" || "$stress_gc" -lt 10 || "$stress_gc" -le "$((base_gc * 5))" ]]; then
    echo "FAIL: CJCJ_GC_STRESS=1 did not multiply ZGC cycles (base=$base_gc stress=$stress_gc)" >&2
    exit 1
fi
echo "PASS: gc_stress_poison (base_gc=$base_gc stress_gc=$stress_gc)"
