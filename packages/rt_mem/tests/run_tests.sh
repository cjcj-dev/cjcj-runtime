#!/usr/bin/env bash
# Reproducible build & execution harness for `cjcj-runtime` L0/L1 substrate
# (`rt_asm`, `rt_sys`, `rt_mem`) using the local read-only `cjc` 0.0.6 SDK.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:-/tmp/v006_reg_sdk/sdk/cangjie}}"
CJC="${SDK_DIR}/bin/cjc"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

BUILD_DIR="$(mktemp -d /tmp/build_cjcj_l0_l1.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

echo "[1/5] Building globalAsm objects"
asm_build="${ROOT_DIR}/scripts/build_asm.sh"
for arch in x86_64 aarch64; do
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "$arch" "${BUILD_DIR}/rt_asm_$arch.o" -DLAYOUT=ON
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "cpu_gate_$arch" "${BUILD_DIR}/cpu_gate_$arch.o"
done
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
