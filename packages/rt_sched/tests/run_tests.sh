#!/usr/bin/env bash
# Reproducible zero-C build & test harness for `cjcj-runtime` Layer 3 (`rt_sched`)
# wired directly onto L0a `rt_asm`, L0b `rt_sys`, and L1a `rt_mem` using the
# local read-only `cjc` 0.0.6 SDK.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-/tmp/v006_reg_sdk/sdk/cangjie}"
CJC="${SDK_DIR}/bin/cjc"
CLANG="${SDK_DIR}/third_party/llvm/bin/clang"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

BUILD_DIR="$(mktemp -d /tmp/build_rt_sched.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

if [[ -n "$(find "${ROOT_DIR}/packages/rt_sched" -name '*.c' -print -quit)" ]]; then
    echo "ERROR: unexpected .c file found in packages/rt_sched" >&2
    exit 1
fi

echo "[1/5] Assembling L0a rt_asm x86_64.S + aarch64.S..."
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/x86_64.S" -o "${BUILD_DIR}/rt_asm_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/aarch64.S" -o "${BUILD_DIR}/rt_asm_aarch64.o"
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S" -o "${BUILD_DIR}/cpu_gate_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S" -o "${BUILD_DIR}/cpu_gate_aarch64.o"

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

echo "[5/5] Linking & running rt_sched_test (9 suites)..."
"${CJC}" "${ROOT_DIR}/packages/rt_sched/tests/rt_sched_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_sched.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_sched_test" -O2

LD_LIBRARY_PATH="${RT_LIB_DIR}:${LD_LIBRARY_PATH:-}" "${BUILD_DIR}/rt_sched_test"
