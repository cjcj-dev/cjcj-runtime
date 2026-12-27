#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CANGJIE_HOME:-}"
BUILD_DIR=""
INSTALL_PREFIX=""
PLATFORM=""
TRIPLE=""
THREADS="OFF"
COMPILE_ONLY="OFF"
BUILD_NATIVE=""
BUILD_WASM=""
DO_VERIFY="1"

usage() {
    sed -n '1,32p' "$0"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sdk) SDK_DIR="$2"; shift 2 ;;
        --build-dir) BUILD_DIR="$2"; shift 2 ;;
        --install-prefix) INSTALL_PREFIX="$2"; shift 2 ;;
        --platform) PLATFORM="$2"; shift 2 ;;
        --triple) TRIPLE="$2"; shift 2 ;;
        --arch)
            case "$2" in
                x86_64|amd64) PLATFORM=linux-x64 ;;
                aarch64|arm64) PLATFORM=linux-aarch64 ;;
                *) echo "ERROR: unsupported --arch '$2'" >&2; exit 2 ;;
            esac
            shift 2 ;;
        --wasm-target) TRIPLE="$2"; shift 2 ;;
        --threads) THREADS=ON; shift ;;
        --compile-only) COMPILE_ONLY=ON; shift ;;
        --native) BUILD_NATIVE=ON; BUILD_WASM=OFF; shift ;;
        --wasm) BUILD_NATIVE=OFF; BUILD_WASM=ON; shift ;;
        --no-native) BUILD_NATIVE=OFF; shift ;;
        --no-wasm) BUILD_WASM=OFF; shift ;;
        --no-verify) DO_VERIFY=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "${SDK_DIR}" ]] || { echo "ERROR: CANGJIE_HOME is not set." >&2; exit 1; }
SDK_DIR="$(cd "${SDK_DIR}" && pwd)"
[[ -x "${SDK_DIR}/bin/cjc" ]] || { echo "ERROR: ${SDK_DIR}/bin/cjc is missing." >&2; exit 1; }

if [[ -z "${PLATFORM}" ]]; then
    case "${TRIPLE}" in
        wasm32-wasi|wasm32-wasip2|wasm32-wasip3|wasm32-js) PLATFORM="${TRIPLE}" ;;
        aarch64-unknown-linux-gnu) PLATFORM=linux-aarch64 ;;
        x86_64-unknown-linux-gnu) PLATFORM=linux-x64 ;;
        aarch64-apple-darwin) PLATFORM=darwin-arm64 ;;
        x86_64-apple-darwin) PLATFORM=darwin-x64 ;;
        x86_64-w64-mingw32) PLATFORM=windows-x64 ;;
        aarch64-linux-android23) PLATFORM=android-aarch64 ;;
        aarch64-linux-ohos) PLATFORM=ohos-aarch64 ;;
        x86_64-linux-ohos) PLATFORM=ohos-x86_64 ;;
        arm64-apple-ios11) PLATFORM=ios-aarch64 ;;
        arm64-apple-ios11-simulator) PLATFORM=ios-simulator-aarch64 ;;
        x86_64-apple-ios11-simulator) PLATFORM=ios-simulator-x86_64 ;;
        *) PLATFORM=linux-x64 ;;
    esac
fi
if [[ -z "${BUILD_NATIVE}" && -z "${BUILD_WASM}" ]]; then
    if [[ "${PLATFORM}" == wasm32-* ]]; then BUILD_NATIVE=OFF; BUILD_WASM=ON; else BUILD_NATIVE=ON; BUILD_WASM=OFF; fi
fi

if [[ -z "${BUILD_DIR}" ]]; then
    BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cjcj-runtime.XXXXXX")"
else
    mkdir -p "${BUILD_DIR}"
    BUILD_DIR="$(cd "${BUILD_DIR}" && pwd)"
fi

GEN_ARGS=()
command -v ninja >/dev/null 2>&1 && GEN_ARGS=(-G Ninja)
CMAKE_ARGS=(
    -S "${ROOT_DIR}" -B "${BUILD_DIR}" "${GEN_ARGS[@]}"
    "-DCANGJIE_HOME=${SDK_DIR}"
    "-DCJCJ_TARGET_PLATFORM=${PLATFORM}"
    "-DCJCJ_BUILD_NATIVE=${BUILD_NATIVE}"
    "-DCJCJ_BUILD_WASM=${BUILD_WASM}"
    "-DCJCJ_COMPILE_ONLY=${COMPILE_ONLY}"
    "-DCJW_THREADS=${THREADS}")
[[ -n "${TRIPLE}" ]] && CMAKE_ARGS+=("-DCJCJ_TARGET_TRIPLE=${TRIPLE}")
[[ -n "${INSTALL_PREFIX}" ]] && CMAKE_ARGS+=("-DCMAKE_INSTALL_PREFIX=${INSTALL_PREFIX}")

echo "[configure] platform=${PLATFORM} triple=${TRIPLE:-default} sdk=${SDK_DIR}"
cmake "${CMAKE_ARGS[@]}"
echo "[build] ${BUILD_DIR}"
cmake --build "${BUILD_DIR}" --parallel
[[ -n "${INSTALL_PREFIX}" ]] && cmake --install "${BUILD_DIR}"

if [[ "${DO_VERIFY}" == 1 && "${COMPILE_ONLY}" == OFF ]]; then
    echo "[verify] zero-C++ source and runtime artifact audit"
    bad_sources="$(find "${ROOT_DIR}/packages" "${ROOT_DIR}/src" -path '*/tests/*' -prune -o -type f \( -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.cxx' -o -name '*.hpp' \) -print)"
    [[ -z "${bad_sources}" ]] || { printf '%s\n' "${bad_sources}" >&2; exit 1; }
    if [[ "${PLATFORM}" == wasm32-* ]]; then
        wasm_tuple="${PLATFORM//-/_}_cjnative"
        [[ -s "${BUILD_DIR}/lib/${wasm_tuple}/libcangjie-runtime.a" ]]
    else
        case "${PLATFORM}" in
            linux-x64) tuple=linux_x86_64_cjnative ;;
            linux-aarch64) tuple=linux_aarch64_cjnative ;;
            darwin-arm64) tuple=darwin_arm64_cjnative ;;
            darwin-x64) tuple=darwin_x86_64_cjnative ;;
            windows-x64) tuple=windows_x86_64_cjnative ;;
            android-aarch64) tuple=android_aarch64_cjnative ;;
            ohos-aarch64) tuple=ohos_aarch64_cjnative ;;
            ohos-x86_64) tuple=ohos_x86_64_cjnative ;;
            ios-aarch64) tuple=ios_arm64_cjnative ;;
            ios-simulator-aarch64) tuple=ios_simulator_arm64_cjnative ;;
            ios-simulator-x86_64) tuple=ios_simulator_x86_64_cjnative ;;
            *) echo "ERROR: no tuple for ${PLATFORM}" >&2; exit 1 ;;
        esac
        [[ -s "${BUILD_DIR}/lib/${tuple}/libcangjie-runtime.a" ]]
    fi
    echo "[verify] PASS"
fi
