#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLANG="${CLANG:-clang}"
TMP_DIR="$(mktemp -d /tmp/cjcj-cpu-gate.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat >"$TMP_DIR/probe.c" <<'EOF'
#include <stdint.h>
extern void __cjcj_cpu_gate(uint64_t requirements);
int main(void) {
    __cjcj_cpu_gate((UINT64_C(1) << 63) | (UINT64_C(1) << 13));
    return 0;
}
EOF

"$CLANG" -target x86_64-unknown-linux-gnu -Wall -Werror \
    -c "$ROOT_DIR/packages/rt_asm/src/x86_64.S" -o "$TMP_DIR/gate.o"
"$CLANG" -target x86_64-unknown-linux-gnu -Wall -Werror \
    "$TMP_DIR/probe.c" "$TMP_DIR/gate.o" -o "$TMP_DIR/probe"

set +e
output="$($TMP_DIR/probe 2>&1)"
status=$?
set -e
test "$status" -eq 1
test "$output" = 'cjcj: CPU feature check failed; missing: AVX512F'
printf 'CPU_GATE_R2G PASS: simulated AVX512F rejection is status 1 with exact diagnostic\n'
