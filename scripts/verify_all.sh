#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CANGJIE_SDK_DIR:-${CANGJIE_HOME:-}}"
PREFIX=""
BUILD_ROOT=""
SKIP_CROSS="0"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sdk) SDK_DIR="$2"; shift 2 ;;
        --install-prefix) PREFIX="$2"; shift 2 ;;
        --build-root) BUILD_ROOT="$2"; shift 2 ;;
        --skip-cross) SKIP_CROSS=1; shift ;;
        -h|--help) sed -n '1,26p' "$0"; exit 0 ;;
        *) echo "ERROR: unknown argument '$1'" >&2; exit 2 ;;
    esac
done

[[ -n "${SDK_DIR}" ]] || { echo "ERROR: pass --sdk or set CANGJIE_HOME." >&2; exit 1; }
SDK_DIR="$(cd "${SDK_DIR}" && pwd)"
[[ -x "${SDK_DIR}/bin/cjc" ]] || { echo "ERROR: ${SDK_DIR}/bin/cjc is missing." >&2; exit 1; }

if [[ -z "${BUILD_ROOT}" ]]; then
    BUILD_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cjcj-runtime-verify.XXXXXX")"
else
    mkdir -p "${BUILD_ROOT}"
    BUILD_ROOT="$(cd "${BUILD_ROOT}" && pwd)"
fi
if [[ -z "${PREFIX}" ]]; then
    PREFIX="${BUILD_ROOT}/prefix"
fi
mkdir -p "${PREFIX}"

echo "[1/4] Linux x86_64 configure, build, install"
bash "${ROOT_DIR}/scripts/build_standalone.sh" \
    --sdk "${SDK_DIR}" --platform linux-x64 \
    --build-dir "${BUILD_ROOT}/linux-x64" --install-prefix "${PREFIX}" --no-verify

echo "[2/4] Installed layout and zero-C++ guard"
lib="${PREFIX}/lib/linux_x86_64_cjnative"
for path in "${lib}/cjstart.o" "${lib}/cjpgo.o" "${lib}/cjNativeStartAndEnd.o" \
    "${PREFIX}/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-runtime.a" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-thread.a" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-aio.a"; do
    [[ -s "${path}" ]] || { echo "ERROR: missing installed artifact ${path}" >&2; exit 1; }
done
module_count="$(find "${PREFIX}/modules/linux_x86_64_cjnative" -name 'rt_*.cjo' -type f | wc -l)"
expected_modules=12
[[ -d "${ROOT_DIR}/packages/rt_net" ]] && expected_modules=13
[[ "${module_count}" -eq "${expected_modules}" ]] || { echo "ERROR: expected ${expected_modules} native modules, got ${module_count}" >&2; exit 1; }
bad_sources="$(find "${ROOT_DIR}/packages" "${ROOT_DIR}/src" -path '*/tests/*' -prune -o -type f \( -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.cxx' -o -name '*.hpp' \) -print)"
[[ -z "${bad_sources}" ]] || { printf '%s\n' "${bad_sources}" >&2; exit 1; }
NM="${SDK_DIR}/third_party/llvm/bin/llvm-nm"
[[ -x "${NM}" ]] || NM="$(command -v nm)"
if "${NM}" --defined-only -g \
    "${PREFIX}/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-runtime.a" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-thread.a" \
    "${PREFIX}/lib/linux_x86_64_cjnative/libcangjie-aio.a" | rg -n '(^|[[:space:]])(_Z|MCC_)'; then
    echo "ERROR: forbidden C++ or legacy MCC symbol found" >&2
    exit 1
fi
# Force every archive member into one consumer, including normally lazy ones.
LD_LLD="${SDK_DIR}/third_party/llvm/bin/ld.lld"
[[ -x "${LD_LLD}" ]] || LD_LLD="$(command -v ld.lld)"
"${LD_LLD}" -r --whole-archive "${lib}"/libcangjie-{runtime,thread,aio}.a \
    --no-whole-archive -o "${BUILD_ROOT}/combined.o"
echo "  PASS: install layout, modules=${module_count}, forbidden_symbols=0"

if [[ "${SKIP_CROSS}" == 0 ]]; then
    echo "[3/4] Cross configure and object compilation"
    for platform in linux-aarch64 darwin-arm64 darwin-x64 windows-x64 android-aarch64 \
        ohos-aarch64 ohos-x86_64 ios-aarch64 ios-simulator-aarch64 ios-simulator-x86_64; do
        build="${BUILD_ROOT}/${platform}"
        cmake -S "${ROOT_DIR}" -B "${build}" \
            -DCANGJIE_HOME="${SDK_DIR}" -DCJCJ_TARGET_PLATFORM="${platform}" \
            -DCJCJ_BUILD_NATIVE=ON -DCJCJ_BUILD_WASM=OFF -DCJCJ_COMPILE_ONLY=ON
        cmake --build "${build}" --target cjcj-runtime-objects --parallel
        echo "  PASS: ${platform}"
    done
    echo "[4/4] Wasm32 WASI and JS configure and object compilation"
    for mode in OFF ON; do
        build="${BUILD_ROOT}/wasm32-wasi-${mode}"
        cmake -S "${ROOT_DIR}" -B "${build}" \
            -DCANGJIE_HOME="${SDK_DIR}" -DCJCJ_TARGET_PLATFORM=wasm32-wasi \
            -DCJCJ_BUILD_NATIVE=OFF -DCJCJ_BUILD_WASM=ON -DCJCJ_COMPILE_ONLY=ON -DCJW_THREADS="${mode}"
        cmake --build "${build}" --target cjcj-runtime-wasm --parallel
        echo "  PASS: wasm32-wasi threads=${mode}"
        build="${BUILD_ROOT}/wasm32-js-${mode}"
        cmake -S "${ROOT_DIR}" -B "${build}" \
            -DCANGJIE_HOME="${SDK_DIR}" -DCJCJ_TARGET_PLATFORM=wasm32-js \
            -DCJCJ_BUILD_NATIVE=OFF -DCJCJ_BUILD_WASM=ON -DCJCJ_COMPILE_ONLY=ON -DCJW_THREADS="${mode}"
        cmake --build "${build}" --target cjcj-runtime-wasm --parallel
        echo "  PASS: wasm32-js threads=${mode}"
        # The JavaScript host layer must never reach a WASI archive.
        if "${NM}" "${BUILD_ROOT}/wasm32-wasi-${mode}/runtime/lib/wasm32_wasi_cjnative/libcangjie-runtime.a" | grep -E 'cjw_js_| T __wasi_'; then
            echo "ERROR: JavaScript host layer found in the wasm32-wasi runtime" >&2
            exit 1
        fi
    done
    wasm_node="${NODE_BIN:-${NODE:-node}}"
    has_wasm_runner=0
    if command -v "${wasm_node}" >/dev/null 2>&1; then
        has_wasm_runner=1
    else
        for wt_cand in "${WASMTIME_BIN:-}" "${HOME:-}/.local/wasmtime/wasmtime" "$(command -v wasmtime 2>/dev/null || true)"; do
            if [[ -n "${wt_cand}" && -x "${wt_cand}" ]] && "${wt_cand}" -W help 2>&1 | grep -q 'exceptions\[=y|n\]'; then
                has_wasm_runner=1
                break
            fi
        done
    fi
    if [[ "${has_wasm_runner}" == 1 ]]; then
        CJC_SDK_DIR="${SDK_DIR}" bash "${ROOT_DIR}/packages/rt_wasm/tests/run_wasm32_test.sh"
        if command -v "${wasm_node}" >/dev/null 2>&1 && [[ -d "${SDK_DIR}/modules/wasm32_js_cjnative" ]]; then
            CJC_SDK_DIR="${SDK_DIR}" bash "${ROOT_DIR}/packages/rt_wasm/tests/run_wasm32_js_test.sh" \
                "${BUILD_ROOT}/wasm32-js-OFF" "${BUILD_ROOT}/wasm32-js-ON"
        else
            echo "  wasm32-js execution skipped because Node or the wasm32-js SDK is unavailable"
        fi
    else
        echo "  Wasm execution skipped because neither Node nor an exception-capable Wasmtime is available"
    fi
else
    echo "[3/4] Cross checks skipped"
fi

echo "VERIFY_ALL PASS native=linux-x64 cross=compile-only"
