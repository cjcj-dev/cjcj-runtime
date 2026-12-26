#!/usr/bin/env bash
# Reproducible build & execution harness for `cjcj-runtime` L0/L1 substrate
# (`rt_asm`, `rt_sys`, `rt_mem`) using the local read-only `cjc` 0.0.6 SDK.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-/tmp/v006_reg_sdk/sdk/cangjie}"
CJC="${SDK_DIR}/bin/cjc"
CLANG="${SDK_DIR}/third_party/llvm/bin/clang"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

BUILD_DIR="$(mktemp -d /tmp/build_cjcj_l0_l1.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

echo "[1/5] Checking .S LOC budget (<300 LOC/arch) & assembling x86_64.S + aarch64.S..."
wc -l "${ROOT_DIR}/packages/rt_asm/src/x86_64.S" "${ROOT_DIR}/packages/rt_asm/src/aarch64.S"
x64_lines=$(wc -l < "${ROOT_DIR}/packages/rt_asm/src/x86_64.S")
a64_lines=$(wc -l < "${ROOT_DIR}/packages/rt_asm/src/aarch64.S")
if [[ "${x64_lines}" -ge 300 || "${a64_lines}" -ge 300 ]]; then
    echo "ERROR: .S file exceeded 300 LOC budget (${x64_lines}, ${a64_lines})" >&2
    exit 1
fi

"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/x86_64.S" -o "${BUILD_DIR}/rt_asm_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/aarch64.S" -o "${BUILD_DIR}/rt_asm_aarch64.o"
"${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S" -o "${BUILD_DIR}/cpu_gate_x86_64.o"
"${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S" -o "${BUILD_DIR}/cpu_gate_aarch64.o"

echo "[2/5] Compiling Layer 0a package: rt_asm..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_asm/src" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_asm.a" -O2

echo "[3/5] Compiling Layer 0b package: rt_sys..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_sys/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_sys.a" -O2

echo "[4/5] Compiling Layer 1a package: rt_mem..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_mem/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_mem.a" -O2

echo "[5/5] Linking & running L0/L1 executable test suite..."
"${CJC}" "${ROOT_DIR}/packages/rt_mem/tests/l0_l1_substrate_test.cj" \
    --import-path "${BUILD_DIR}" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/l0_l1_substrate_test" -O2

LD_LIBRARY_PATH="${RT_LIB_DIR}:${LD_LIBRARY_PATH:-}" "${BUILD_DIR}/l0_l1_substrate_test"
