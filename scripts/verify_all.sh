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
for path in \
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
echo "  PASS: install layout, modules=${module_count}, forbidden_symbols=0"

if [[ "${SKIP_CROSS}" == 0 ]]; then
    echo "[3/4] Cross configure and object compilation"
    for platform in linux-aarch64 darwin-arm64 windows-x64; do
        build="${BUILD_ROOT}/${platform}"
        cmake -S "${ROOT_DIR}" -B "${build}" \
            -DCANGJIE_HOME="${SDK_DIR}" -DCJCJ_TARGET_PLATFORM="${platform}" \
            -DCJCJ_BUILD_NATIVE=ON -DCJCJ_BUILD_WASM=OFF -DCJCJ_COMPILE_ONLY=ON
        cmake --build "${build}" --target cjcj-runtime-asm --parallel
        echo "  PASS: ${platform}"
    done
    echo "[4/4] Wasm32 WASI configure and object compilation"
    build="${BUILD_ROOT}/wasm32-wasi"
    cmake -S "${ROOT_DIR}" -B "${build}" \
        -DCANGJIE_HOME="${SDK_DIR}" -DCJCJ_TARGET_PLATFORM=wasm32-wasi \
        -DCJCJ_BUILD_NATIVE=OFF -DCJCJ_BUILD_WASM=ON -DCJCJ_COMPILE_ONLY=ON -DCJW_THREADS=OFF
    cmake --build "${build}" --target cjcj-runtime-wasm --parallel
    echo "  PASS: wasm32-wasi"
else
    echo "[3/4] Cross checks skipped"
fi

echo "VERIFY_ALL PASS native=linux-x64 cross=compile-only"
