#!/usr/bin/env bash
# Set CANGJIE_HOME to the compiler SDK. Pass a directory containing the
# standalone libcangjie-runtime.so to test a separate install prefix.
set -euo pipefail
: "${CANGJIE_HOME:?Set CANGJIE_HOME to the Cangjie SDK}"
target="linux_$(uname -m)_cjnative"
sdk_runtime="$CANGJIE_HOME/runtime/lib/$target"
runtime="${1:-$sdk_runtime}"
test -f "$runtime/libcangjie-runtime.so"
tests="$(cd "$(dirname "$0")" && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
for name in mn_stress mn_oom mn_fanout mn_deadline mn_socket c2n_stack_grow mn_static_init_spawn mn_snapshot mn_foreign mn_shutdown; do
    "$CANGJIE_HOME/bin/cjc" -O2 "$tests/fixtures/$name.cj" -o "$build/$name"
done
export LD_LIBRARY_PATH="$runtime:$sdk_runtime:$CANGJIE_HOME/lib/$target:$CANGJIE_HOME/third_party/llvm/lib"
for size in 64MB 256MB; do
    export cjHeapSize="$size"
    for n in 1 4 32; do
        echo "heap=$size workers=$n"
        cjProcessorNum="$n" timeout 60 "$build/mn_stress"
        cjProcessorNum="$n" timeout 20 "$build/mn_deadline"
        cjProcessorNum="$n" timeout 60 "$build/mn_socket"
        cjProcessorNum="$n" timeout 30 "$build/mn_foreign"
    done
    timeout 20 "$build/mn_oom"
done
cjProcessorNum=4 timeout 60 "$build/mn_fanout"
timeout 30 "$build/c2n_stack_grow"
CJCJ_STACK_GUARD=1 timeout 30 "$build/c2n_stack_grow"
timeout 30 "$build/mn_static_init_spawn"
cjProcessorNum=4 timeout 30 "$build/mn_snapshot"
cjProcessorNum=4 timeout 30 "$build/mn_shutdown"
