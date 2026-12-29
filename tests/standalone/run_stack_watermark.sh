#!/usr/bin/env bash
# No arguments runs the unit test and its negative control. Pass two
# standalone library directories to benchmark one binary against both.
set -euo pipefail
: "${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
tests="$(cd "$(dirname "$0")" && pwd)"
if [[ $# == 0 ]]; then
    # Reuse the package runner's exact dependency, isolation and RED helpers.
    # Keep changes to its suite selection local to this invocation.
    pkg="$(cd "$tests/../../packages/rt_zgc_cycle" && pwd)"
    {
        # Load the build steps and expect_red from the shared runner.
        sed -n -e '/^PKG_DIR=/d' -e '1,/^build_engine .*green"/p' \
            -e '/^expect_red() {/,/^}/p' "$pkg/tests/run_tests.sh"
        cat <<'RED'
timeout 60 "$B/green/rt_zgc_cycle_test" stack-watermark
expect_red no-stack-repin z_roots_live.cj \
    '        zRepinStack(h, sp, high, fp, old)' \
    stack-watermark 'late raw reference vetoes evacuation' minor
RED
    } | PKG_DIR="$pkg" bash
    exit
fi
[[ $# == 2 ]] || { echo "usage: $0 [baseline-lib-dir candidate-lib-dir]" >&2; exit 2; }
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
tuple="linux_$(uname -m)_cjnative"
"$CANGJIE_HOME/bin/cjc" -O2 "$tests/fixtures/stack_watermark.cj" -o "$build/bench"
unset CJCJ_SCHED_MODE
export cjProcessorNum=4 cjHeapSize=256MB
for count in 1024 4096 16384; do
    variant=baseline
    for lib in "$@"; do
        test -f "$lib/libcangjie-runtime.so"
        echo "$variant runtime=$lib"
        LD_LIBRARY_PATH="$lib:$CANGJIE_HOME/runtime/lib/$tuple:$CANGJIE_HOME/lib/$tuple:$CANGJIE_HOME/third_party/llvm/lib" \
            timeout 90 "$build/bench" "$count" "$variant"
        variant=candidate
    done
done
