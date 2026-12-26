#!/usr/bin/env bash
# Stage A 1:1 wasm32-wasi Cross-Compilation, Symbol Audit & Live Wasmtime / Node WASI Test Runner
# for Pure-Cangjie `cjcj-runtime/packages/rt_wasm/`.
#
# Usage:
#   bash /root/cj_build/cjcj-runtime/packages/rt_wasm/tests/run_wasm32_test.sh
#
# Read-only SDKs used (never modified):
#   - CJC_SDK_DIR   (default: /tmp/v006_reg_sdk/sdk/cangjie — cjc 0.0.6 + LLVM 23.1.8)
#   - WASI_SDK_DIR  (default: /tmp/wavec/sdk — wasm32_wasi_cjnative stdlib modules + wasi-sysroot)
#   - WASMTIME_BIN  (default: /root/.local/wasmtime/wasmtime)
#
# All intermediate build files live in a temporary `/tmp/rt_wasm_wasm32.*` directory
# that is automatically removed on exit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RT_WASM_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CJC_SDK_DIR="${CJC_SDK_DIR:-/tmp/v006_reg_sdk/sdk/cangjie}"
WASI_SDK_DIR="${WASI_SDK_DIR:-/tmp/wavec/sdk}"
WASMTIME_BIN="${WASMTIME_BIN:-/root/.local/wasmtime/wasmtime}"
NODE_BIN="${NODE_BIN:-node}"

LLVM_BIN="${CJC_SDK_DIR}/third_party/llvm/bin"
WASI_SYSROOT="${WASI_SDK_DIR}/third_party/wasi-sysroot"

for req in "${CJC_SDK_DIR}/bin/cjc" "${LLVM_BIN}/llc" "${LLVM_BIN}/clang" "${LLVM_BIN}/wasm-ld" "${LLVM_BIN}/llvm-nm" "${WASI_SYSROOT}/lib/wasm32-wasi/crt1-command.o"; do
    if [[ ! -e "${req}" ]]; then
        echo "ERROR: required toolchain artifact not found: ${req}" >&2
        exit 1
    fi
done

WORK_DIR="$(mktemp -d /tmp/rt_wasm_wasm32.XXXXXX)"
trap 'rm -rf "${WORK_DIR}"' EXIT

# Construct an ephemeral read-only symlink view combining cjc 0.0.6 + LLVM 23.1.8
# with wasm32_wasi_cjnative stdlib modules and wasi-sysroot.
SDK_VIEW="${WORK_DIR}/sdk"
mkdir -p "${SDK_VIEW}/modules" "${SDK_VIEW}/lib" "${SDK_VIEW}/runtime/lib" "${SDK_VIEW}/third_party" \
         "${WORK_DIR}/temps_lib" "${WORK_DIR}/temps_test"
ln -s "${CJC_SDK_DIR}/bin" "${SDK_VIEW}/bin"
ln -s "${CJC_SDK_DIR}/include" "${SDK_VIEW}/include"
ln -s "${CJC_SDK_DIR}/schema" "${SDK_VIEW}/schema"
ln -s "${CJC_SDK_DIR}/tools" "${SDK_VIEW}/tools"
ln -s "${CJC_SDK_DIR}/third_party/llvm" "${SDK_VIEW}/third_party/llvm"
ln -s "${WASI_SYSROOT}" "${SDK_VIEW}/third_party/wasi-sysroot"
ln -s "${CJC_SDK_DIR}/modules/linux_x86_64_cjnative" "${SDK_VIEW}/modules/linux_x86_64_cjnative"
ln -s "${WASI_SDK_DIR}/modules/wasm32_wasi_cjnative" "${SDK_VIEW}/modules/wasm32_wasi_cjnative"
ln -s "${CJC_SDK_DIR}/lib/linux_x86_64_cjnative" "${SDK_VIEW}/lib/linux_x86_64_cjnative"
ln -s "${WASI_SDK_DIR}/lib/wasm32_wasi_cjnative" "${SDK_VIEW}/lib/wasm32_wasi_cjnative"
ln -s "${CJC_SDK_DIR}/runtime/lib/linux_x86_64_cjnative" "${SDK_VIEW}/runtime/lib/linux_x86_64_cjnative"
ln -s "${WASI_SDK_DIR}/runtime/lib/wasm32_wasi_cjnative" "${SDK_VIEW}/runtime/lib/wasm32_wasi_cjnative"

echo "==========================================================================="
echo "  Stage A rt_wasm: 1:1 wasm32-wasi Cross-Compilation & Live Execution"
echo "==========================================================================="

echo "[1/5] Cross-compiling standalone librt_wasm.a (--target=wasm32-wasi -O2)..."
CANGJIE_HOME="${SDK_VIEW}" "${SDK_VIEW}/bin/cjc" \
    --freestanding \
    --target=wasm32-wasi \
    --save-temps="${WORK_DIR}/temps_lib" \
    "${RT_WASM_DIR}/wasm_heap.cj" \
    "${RT_WASM_DIR}/wasm_roots.cj" \
    "${RT_WASM_DIR}/wasm_gc.cj" \
    "${RT_WASM_DIR}/wasm_runtime.cj" \
    --output-type=staticlib -O2 \
    -o "${WORK_DIR}/librt_wasm.a"

LIB_BYTES="$(stat -c '%s' "${WORK_DIR}/librt_wasm.a")"
EXPORTED_CJW="$("${LLVM_BIN}/llvm-nm" --defined-only "${WORK_DIR}/librt_wasm.a" | awk '$2=="T" && $3~/^cjw_/ {n++} END {print n+0}')"
UNDEF_COUNT="$("${LLVM_BIN}/llvm-nm" -u "${WORK_DIR}/librt_wasm.a" | awk '$1=="U" {n++} END {print n+0}')"
echo "  librt_wasm.a (wasm32-wasi -O2): ${LIB_BYTES} bytes, ${EXPORTED_CJW} exported T cjw_* symbols, ${UNDEF_COUNT} undefined symbols"

echo "[2/5] Auditing llvm-nm -u undefined symbols in librt_wasm.a (wasm32-wasi)..."
"${LLVM_BIN}/llvm-nm" -u "${WORK_DIR}/librt_wasm.a" | sed 's/^/  /'

echo "[3/5] Cross-compiling rt_wasm + wasm_alloc_test.cj (--target=wasm32-wasi -O2)..."
CANGJIE_HOME="${SDK_VIEW}" "${SDK_VIEW}/bin/cjc" \
    --freestanding \
    --target=wasm32-wasi \
    --save-temps="${WORK_DIR}/temps_test" \
    "${RT_WASM_DIR}/wasm_heap.cj" \
    "${RT_WASM_DIR}/wasm_roots.cj" \
    "${RT_WASM_DIR}/wasm_gc.cj" \
    "${RT_WASM_DIR}/wasm_runtime.cj" \
    "${RT_WASM_DIR}/wasm_alloc_test.cj" \
    --output-type=obj -O2 \
    -o "${WORK_DIR}/rt_wasm_test_legacy.o"

# Re-emit object from post-opt bitcode with modern standard Wasm EH (`try_table`) for Wasmtime 51+
"${LLVM_BIN}/llc" -mtriple=wasm32-unknown-wasi -O2 -filetype=obj \
    -mattr=+exception-handling -wasm-enable-eh -wasm-use-legacy-eh=false \
    "${WORK_DIR}/temps_test/rt_wasm.opt.bc" \
    -o "${WORK_DIR}/rt_wasm_test_modern.o"

# Compile freestanding wasm32-wasi linear-memory harness (0 CjWasmHeap.c, 0 libcangjie-runtime.a!)
"${LLVM_BIN}/clang" --target=wasm32-wasip1 --sysroot="${WASI_SYSROOT}" \
    -O2 -Wall -Wextra -Werror -c \
    "${SCRIPT_DIR}/wasm32_wasi_harness.c" \
    -o "${WORK_DIR}/wasm32_wasi_harness.o"

# Link freestanding .wasm binaries (modern EH for Wasmtime 51+, legacy EH for default Node WASI).
link_freestanding() {
    local obj_in="$1"
    local wasm_out="$2"
    "${LLVM_BIN}/wasm-ld" \
        -o "${wasm_out}" \
        --fatal-warnings --gc-sections --strip-all \
        "${WASI_SYSROOT}/lib/wasm32-wasi/crt1-command.o" \
        -z stack-size=1048576 --stack-first \
        "${WORK_DIR}/wasm32_wasi_harness.o" \
        "${obj_in}" \
        -L"${WASI_SYSROOT}/lib/wasm32-wasi" -lc
}

link_freestanding "${WORK_DIR}/rt_wasm_test_modern.o" "${WORK_DIR}/rt_wasm_test_modern.wasm"
link_freestanding "${WORK_DIR}/rt_wasm_test_legacy.o" "${WORK_DIR}/rt_wasm_test_legacy.wasm"

MODERN_BYTES="$(stat -c '%s' "${WORK_DIR}/rt_wasm_test_modern.wasm")"
LEGACY_BYTES="$(stat -c '%s' "${WORK_DIR}/rt_wasm_test_legacy.wasm")"
echo "  Freestanding .wasm binaries linked with ZERO CjWasmHeap.c / ZERO libcangjie-runtime.a:"
echo "    rt_wasm_test_modern.wasm (try_table EH): ${MODERN_BYTES} bytes"
echo "    rt_wasm_test_legacy.wasm (legacy EH):    ${LEGACY_BYTES} bytes"

echo "[4/5] Executing LIVE on Wasmtime (${WASMTIME_BIN})..."
"${WASMTIME_BIN}" run -W exceptions=y "${WORK_DIR}/rt_wasm_test_modern.wasm"

echo "[5/5] Executing LIVE on Node WASI (${NODE_BIN})..."
"${NODE_BIN}" --input-type=module -e '
import { readFile } from "node:fs/promises";
import { WASI } from "node:wasi";
const wasi = new WASI({ version: "preview1", args: ["rt_wasm_test.wasm"], env: {} });
const wasm = await WebAssembly.compile(await readFile(process.argv[1]));
const inst = await WebAssembly.instantiate(wasm, wasi.getImportObject());
const rc = wasi.start(inst);
process.exit(rc ?? 0);
' "${WORK_DIR}/rt_wasm_test_legacy.wasm"

echo "==========================================================================="
echo "  Stage A rt_wasm wasm32-wasi LIVE Wasmtime + Node WASI VERIFIED GREEN!"
echo "==========================================================================="
