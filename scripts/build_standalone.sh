#!/usr/bin/env bash
# Standalone pure-Cangjie build and verification driver for `cjcj-runtime`.
#
# Uses ONLY standard `CANGJIE_HOME` (v0.0.8+ `--freestanding` cjc) with zero
# C++ source files and zero legacy `CJW_*`/`CJCJ_SELFHOST_CJC` variables.
#
# Builds:
#   (a) All 12 native freestanding packages (`rt_asm..rt_diag`) ->
#       `<build>/lib/libcjcj-runtime-selfhost.a` + `<build>/modules/rt_*.cjo`
#   (b) Pure-Cangjie Wasm32 `rt_wasm` ->
#       `<build>/lib/librt_wasm.a` + `<build>/modules/wasm32/rt_wasm.cjo`
#   (c) Standalone pure-Cangjie `libcangjie-runtime.{so,a}` (zero C++ files,
#       linked with `src/local_export.map`) -> `<build>/lib/libcangjie-runtime.{so,a}`
#
# Usage:
#   CANGJIE_HOME=/path/to/cangjie-sdk bash scripts/build_standalone.sh [options]
#
# Options:
#   --sdk <dir>             Override CANGJIE_HOME
#   --build-dir <dir>       CMake build directory (default: temporary directory cleaned on exit unless specified)
#   --install-prefix <dir>  Optional `cmake --install` destination
#   --arch <x86_64|aarch64> Native target architecture (default: host arch)
#   --wasm-target <triple>  Wasm32 target triple (default: wasm32-wasi)
#   --no-native             Skip native 12-package + libcangjie-runtime.{so,a} build
#   --no-wasm               Skip Wasm32 rt_wasm build
#   --no-verify             Skip post-build ABI / symbol / zero-C++ audit
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CANGJIE_HOME:-}"
BUILD_DIR=""
INSTALL_PREFIX=""
TARGET_ARCH=""
WASM_TARGET="wasm32-wasi"
BUILD_NATIVE="ON"
BUILD_WASM="ON"
DO_VERIFY="1"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sdk) SDK_DIR="$2"; shift 2 ;;
        --build-dir) BUILD_DIR="$2"; shift 2 ;;
        --install-prefix) INSTALL_PREFIX="$2"; shift 2 ;;
        --arch) TARGET_ARCH="$2"; shift 2 ;;
        --wasm-target) WASM_TARGET="$2"; shift 2 ;;
        --no-native) BUILD_NATIVE="OFF"; shift ;;
        --no-wasm) BUILD_WASM="OFF"; shift ;;
        --no-verify) DO_VERIFY="0"; shift ;;
        -h|--help)
            sed -n '2,28p' "$0"
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument '$1'" >&2
            exit 2
            ;;
    esac
done

if [[ -z "${SDK_DIR}" ]]; then
    echo "ERROR: CANGJIE_HOME is not set. Export CANGJIE_HOME=<sdk> or pass --sdk <sdk>." >&2
    exit 1
fi
SDK_DIR="$(cd "${SDK_DIR}" && pwd)"
if [[ ! -x "${SDK_DIR}/bin/cjc" ]]; then
    echo "ERROR: CANGJIE_HOME='${SDK_DIR}' has no executable bin/cjc." >&2
    exit 1
fi

TEMP_BUILD="0"
if [[ -z "${BUILD_DIR}" ]]; then
    BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cjcj_runtime_standalone.XXXXXX")"
    TEMP_BUILD="1"
    trap 'rm -rf "${BUILD_DIR}"' EXIT
else
    mkdir -p "${BUILD_DIR}"
    BUILD_DIR="$(cd "${BUILD_DIR}" && pwd)"
fi

GEN_ARGS=()
if command -v ninja >/dev/null 2>&1; then
    GEN_ARGS=(-G Ninja)
fi

CMAKE_ARGS=(
    -S "${ROOT_DIR}"
    -B "${BUILD_DIR}"
    "${GEN_ARGS[@]}"
    "-DCANGJIE_HOME=${SDK_DIR}"
    "-DCJCJ_BUILD_NATIVE=${BUILD_NATIVE}"
    "-DCJCJ_BUILD_WASM=${BUILD_WASM}"
    "-DCJCJ_WASM_TARGET=${WASM_TARGET}"
)
if [[ -n "${TARGET_ARCH}" ]]; then
    CMAKE_ARGS+=("-DCJCJ_TARGET_ARCH=${TARGET_ARCH}")
fi
if [[ -n "${INSTALL_PREFIX}" ]]; then
    CMAKE_ARGS+=("-DCMAKE_INSTALL_PREFIX=${INSTALL_PREFIX}")
fi

echo "==========================================================================="
echo "  cjcj-runtime Standalone Build"
echo "  CANGJIE_HOME=${SDK_DIR}"
echo "  BUILD_DIR=${BUILD_DIR}"
echo "  NATIVE=${BUILD_NATIVE} WASM=${BUILD_WASM} (${WASM_TARGET})"
echo "==========================================================================="

cmake "${CMAKE_ARGS[@]}"
cmake --build "${BUILD_DIR}" --parallel

if [[ -n "${INSTALL_PREFIX}" ]]; then
    cmake --install "${BUILD_DIR}"
fi

if [[ "${DO_VERIFY}" == "1" ]]; then
    echo "[verify] Checking standalone pure-Cangjie build artifacts..."
    LLVM_AR="${SDK_DIR}/third_party/llvm/bin/llvm-ar"
    [[ -x "${LLVM_AR}" ]] || LLVM_AR="ar"
    LLVM_NM="${SDK_DIR}/third_party/llvm/bin/llvm-nm"
    [[ -x "${LLVM_NM}" ]] || LLVM_NM="nm"

    if [[ "${BUILD_NATIVE}" == "ON" ]]; then
        NATIVE_PKGS=(rt_asm rt_sys rt_mem rt_obj rt_loader rt_zgc rt_sched rt_zgc_cycle rt_sync rt_eh rt_api rt_diag)
        for pkg in "${NATIVE_PKGS[@]}"; do
            cjo="${BUILD_DIR}/modules/${pkg}.cjo"
            if [[ ! -s "${cjo}" ]]; then
                echo "ERROR: missing or empty module ${cjo}" >&2
                exit 1
            fi
        done
        echo "  [PASS] All ${#NATIVE_PKGS[@]} native .cjo modules present under ${BUILD_DIR}/modules/"

        for art in \
            "${BUILD_DIR}/lib/libcjcj-runtime-selfhost.a" \
            "${BUILD_DIR}/lib/libcangjie-runtime.a" \
            "${BUILD_DIR}/lib/libcangjie-runtime.so"; do
            if [[ ! -s "${art}" ]]; then
                echo "ERROR: missing or empty artifact ${art}" >&2
                exit 1
            fi
        done

        # Verify standalone libcangjie-runtime.so dynamic export hygiene:
        #   - 0 C++ mangled (_Z*) exports
        #   - 0 unprefixed MCC_* exports
        #   - canonical pure-Cangjie _CN* + _CGP* + CJ_MCC_* + __ccc_personality_v0 exports present
        SO="${BUILD_DIR}/lib/libcangjie-runtime.so"
        DYNSYM="$("${LLVM_NM}" -D --defined-only "${SO}")"
        cxx_count=$(printf '%s\n' "${DYNSYM}" | awk '$3 ~ /^_Z/ {c++} END {print c+0}')
        raw_mcc_count=$(printf '%s\n' "${DYNSYM}" | awk '$3 ~ /^MCC_/ {c++} END {print c+0}')
        cn_count=$(printf '%s\n' "${DYNSYM}" | awk '$3 ~ /^_CN/ {c++} END {print c+0}')
        cgp_count=$(printf '%s\n' "${DYNSYM}" | awk '$3 ~ /^_CGP/ {c++} END {print c+0}')
        cjmcc_count=$(printf '%s\n' "${DYNSYM}" | awk '$3 ~ /^CJ_MCC_/ {c++} END {print c+0}')
        gate_count=$(printf '%s\n' "${DYNSYM}" | awk '{sym=$NF; sub(/@@.*/, "", sym); if (sym == "_CGP_cjcj_cpu_gate") c++} END {print c+0}')

        if [[ "${cxx_count}" -ne 0 ]]; then
            echo "ERROR: standalone libcangjie-runtime.so exported ${cxx_count} C++ (_Z*) symbols" >&2
            exit 1
        fi
        if [[ "${raw_mcc_count}" -ne 0 ]]; then
            echo "ERROR: standalone libcangjie-runtime.so leaked ${raw_mcc_count} unprefixed MCC_* symbols" >&2
            exit 1
        fi
        if [[ "${cn_count}" -lt 150 || "${cgp_count}" -ne 34 || "${gate_count}" -ne 1 || "${cjmcc_count}" -lt 50 ]]; then
            echo "ERROR: unexpected export counts in ${SO}: _CN*=${cn_count} _CGP*=${cgp_count} gate=${gate_count} CJ_MCC_*=${cjmcc_count}" >&2
            exit 1
        fi
        echo "  [PASS] Standalone libcangjie-runtime.so hygiene: _Z*=${cxx_count}, MCC_*=${raw_mcc_count}, _CN*=${cn_count}, _CGP*=${cgp_count}, gate=${gate_count}, CJ_MCC_*=${cjmcc_count}"
    fi

    if [[ "${BUILD_WASM}" == "ON" ]]; then
        WASM_A="${BUILD_DIR}/lib/librt_wasm.a"
        WASM_CJO="${BUILD_DIR}/modules/wasm32/rt_wasm.cjo"
        if [[ ! -s "${WASM_A}" || ! -s "${WASM_CJO}" ]]; then
            echo "ERROR: missing or empty Wasm32 outputs (${WASM_A}, ${WASM_CJO})" >&2
            exit 1
        fi
        if ! "${LLVM_AR}" t "${WASM_A}" | grep -qx 'rt_wasm.o'; then
            echo "ERROR: ${WASM_A} does not contain rt_wasm.o" >&2
            exit 1
        fi
        wasm_cn_count=$("${LLVM_NM}" --defined-only -g "${WASM_A}" | awk '$3 ~ /^_CN7rt_wasm/ {c++} END {print c+0}')
        if [[ "${wasm_cn_count}" -lt 20 ]]; then
            echo "ERROR: ${WASM_A} exported only ${wasm_cn_count} _CN7rt_wasm* symbols" >&2
            exit 1
        fi
        echo "  [PASS] Wasm32 librt_wasm.a + rt_wasm.cjo verified (_CN7rt_wasm*=${wasm_cn_count})"
    fi
fi

echo "==========================================================================="
echo "  cjcj-runtime Standalone Build: PASS"
echo "==========================================================================="
