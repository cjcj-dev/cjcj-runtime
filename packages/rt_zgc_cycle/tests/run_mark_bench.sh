#!/usr/bin/env bash
# Set CANGJIE_HOME. Compare the worktree with the stack-watermark base.
set -euo pipefail
PKG_DIR="$(cd "$(dirname "$0")/.." && pwd)"
base="${1:-4a1f865784}"
pairs="${2:-5}"
# Reuse the suite's isolated package, linker settings and dependency build.
source <(sed -e '/^PKG_DIR=/d' -e '/^echo "== engine and suite"/,$d' "$PKG_DIR/tests/run_tests.sh")
git -C "$ROOT/.." archive "$base" packages/rt_zgc_cycle | tar -x -C "$B"
baseline="$B/packages/rt_zgc_cycle"
sed -e '/^main(/,$d' -e 's/^import rt_zgc_cycle\./import test_zgc_cycle./' \
    "$baseline/tests/rt_zgc_cycle_test.cj" > "$B/rt_zgc_cycle_test.cj"
# The suite's tight-heap stress fixture normally runs synchronously.
# Start the same helper pool in both engines before spawning mutators.
sed -i '/^func testStress(/,/^}/ {
    /let m = zMutatorCreate(h, 4u64)/a\        if (i == 0u64) { benchPool(m) }
}' "$B/rt_zgc_cycle_test.cj"
grep -q 'benchPool(m)' "$B/rt_zgc_cycle_test.cj"
cat "$PKG_DIR/tests/mark_bench.cj" >> "$B/rt_zgc_cycle_test.cj"
for variant in base candidate; do
    src="$baseline/src"
    if [[ $variant == candidate ]]; then src="$PKG_DIR/src"; fi
    mkdir -p "$B/$variant/src"
    cp "$src"/*.cj "$B/$variant/src/"
    # Use two unused words in the test heap header. Time the same call
    # sites in both versions, including worker dispatch and join.
    sed -i '
        /^    zDispatch(h, if .*Z_JOB_MARK_YOUNG/i\    let startFollow = UInt64(schedMonotonicNanos())
        /^    zDispatch(h, if .*Z_JOB_MARK_YOUNG/a\    zAdd(h + 1800u64, UInt64(schedMonotonicNanos()) - startFollow)
        /let pending = zClearWeakReferences/i\    let startWeak = UInt64(schedMonotonicNanos())
        /let pending = zClearWeakReferences/a\    zAdd(h + 1808u64, UInt64(schedMonotonicNanos()) - startWeak)
    ' "$B/$variant/src/z_driver.cj"
    grep -q 'zAdd(h + 1800u64' "$B/$variant/src/z_driver.cj"
    grep -q 'zAdd(h + 1808u64' "$B/$variant/src/z_driver.cj"
    build_engine "$B/$variant/src" "$B/$variant"
done
for ((i=1; i<=pairs; i++)); do
    order="base candidate"
    if ((i % 2 == 0)); then order="candidate base"; fi
    for bench in graph array weak continues; do
        for variant in $order; do
            echo "pair=$i test=$bench variant=$variant"
            timeout 120 "$B/$variant/rt_zgc_cycle_test" "$bench"
        done
    done
done
