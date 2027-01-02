#!/usr/bin/env bash
# Reproducible build & execution harness for `cjcj-runtime` Layer 2 `rt_zgc`
# wired onto Layer 0/1 `rt_asm` + `rt_sys` + `rt_mem` hardware atomics & IntrusiveList.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}}"
CJC="${SDK_DIR}/bin/cjc"
RT_LIB_DIR="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative"

BUILD_DIR="$(mktemp -d /tmp/build_cjcj_rt_zgc.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

echo "[1/6] Building globalAsm objects"
asm_build="${ROOT_DIR}/scripts/build_asm.sh"
for arch in x86_64; do
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "$arch" "${BUILD_DIR}/rt_asm_$arch.o" -DLAYOUT=ON
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "cpu_gate_$arch" "${BUILD_DIR}/cpu_gate_$arch.o"
done
echo "[2/6] Compiling Layer 0a: rt_asm..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_asm/src" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_asm.a" -O2

echo "[3/6] Compiling Layer 0b: rt_sys..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_sys/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_sys.a" -O2

echo "[4/6] Compiling Layer 1a: rt_mem..."
"${CJC}" -p "${ROOT_DIR}/packages/rt_mem/src" \
    --import-path "${BUILD_DIR}" \
    --output-type=staticlib \
    -o "${BUILD_DIR}/librt_mem.a" -O2

echo "[5/6] Compiling Layer 2 production staticlib: rt_zgc (z_*.cj)..."
"${CJC}" --output-type=staticlib -O2 \
    --import-path "${BUILD_DIR}" \
    "${ROOT_DIR}/packages/rt_zgc/src"/z_*.cj \
    -o "${BUILD_DIR}/librt_zgc.a"

# The hosted test framework already imports rt_zgc through the SDK runtime.
# Compile only the tests and link the production archive built above.
echo "[6/6] Compiling & running rt_zgc suite (incl. IntrusiveList + 4-thread hardware atomics)..."
"${CJC}" --test-only -O2 -Woff unused \
    --import-path "${BUILD_DIR}" \
    -p "${ROOT_DIR}/packages/rt_zgc/src" \
    "${BUILD_DIR}/librt_zgc.a" \
    "${BUILD_DIR}/librt_mem.a" \
    "${BUILD_DIR}/librt_sys.a" \
    "${BUILD_DIR}/librt_asm.a" \
    "${BUILD_DIR}/rt_asm_x86_64.o" \
    "${BUILD_DIR}/cpu_gate_x86_64.o" \
    -o "${BUILD_DIR}/rt_zgc_test"

LD_LIBRARY_PATH="${RT_LIB_DIR}:${LD_LIBRARY_PATH:-}" "${BUILD_DIR}/rt_zgc_test" --no-color
