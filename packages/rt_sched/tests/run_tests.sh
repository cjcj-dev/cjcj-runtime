#!/usr/bin/env bash
# Reproducible zero-C build & test harness for `cjcj-runtime` Layer 3 (`rt_sched`)
# wired directly onto L0a `rt_asm`, L0b `rt_sys`, and L1a `rt_mem` using the
# local read-only `cjc` 0.0.6 SDK.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:-/tmp/v006_reg_sdk/sdk/cangjie}}"
CJC="${SDK_DIR}/bin/cjc"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

BUILD_DIR="$(mktemp -d /tmp/build_rt_sched.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

if [[ -n "$(find "${ROOT_DIR}/packages/rt_sched" -name '*.c' -print -quit)" ]]; then
    echo "ERROR: unexpected .c file found in packages/rt_sched" >&2
    exit 1
fi

echo "[1/5] Building globalAsm objects"
asm_build="${ROOT_DIR}/scripts/build_asm.sh"
for arch in x86_64 aarch64; do
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "$arch" "${BUILD_DIR}/rt_asm_$arch.o" -DLAYOUT=ON
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "cpu_gate_$arch" "${BUILD_DIR}/cpu_gate_$arch.o"
done
echo "[2/5] Compiling L0a rt_asm & L0b rt_sys..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_asm/src" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_asm.a" -O2
"${CJC}" -p "${ROOT_DIR}/packages/rt_sys/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_sys.a" -O2

echo "[3/5] Compiling L1a rt_mem..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_mem/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_mem.a" -O2

echo "[4/5] Compiling L3 rt_sched (0 .c files)..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_sched" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_sched.a" -O2

# This executable contains a second scheduler. Keep its private layout,
# hooks and global state isolated from the SDK runtime that executes spawn.
echo '{ local: *; };' > "${BUILD_DIR}/test.map"
echo "[5/5] Linking & running rt_sched_test (13 suites)..."
"${CJC}" "${ROOT_DIR}/packages/rt_sched/tests/rt_sched_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_sched.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    --link-option="--version-script=${BUILD_DIR}/test.map" \
    -o "${BUILD_DIR}/rt_sched_test" -O2

LD_LIBRARY_PATH="${RT_LIB_DIR}:${LD_LIBRARY_PATH:-}" "${BUILD_DIR}/rt_sched_test"
