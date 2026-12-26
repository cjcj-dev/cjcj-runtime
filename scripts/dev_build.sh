#!/usr/bin/env bash
# Incremental dev build of the cjcj-runtime base archives into a persistent dir.
# Usage: dev_build.sh <build-dir> [pkg...]   (pkgs: asm sys mem obj zgc sched api loader eh sync)
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-/tmp/v006_reg_sdk/sdk/cangjie}"
CJC="${SDK_DIR}/bin/cjc"
CLANG="${SDK_DIR}/third_party/llvm/bin/clang"
B="$1"; shift
mkdir -p "$B"
for p in "$@"; do
  case "$p" in
    asm)
      "${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c "${ROOT_DIR}/packages/rt_asm/src/x86_64.S" -o "$B/rt_asm_x86_64.o"
      "${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c "${ROOT_DIR}/packages/rt_asm/src/aarch64.S" -o "$B/rt_asm_aarch64.o"
      "${CLANG}" --target=x86_64-unknown-linux-gnu -Wall -Werror -c "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S" -o "$B/cpu_gate_x86_64.o"
      "${CLANG}" --target=aarch64-unknown-linux-gnu -Wall -Werror -c "${ROOT_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S" -o "$B/cpu_gate_aarch64.o"
      "${CJC}" -p "${ROOT_DIR}/packages/rt_asm/src" --output-type=staticlib -o "$B/librt_asm.a" -O2 ;;
    sys) "${CJC}" -p "${ROOT_DIR}/packages/rt_sys/src" --import-path "$B" --output-type=staticlib -o "$B/librt_sys.a" -O2 ;;
    mem) "${CJC}" -p "${ROOT_DIR}/packages/rt_mem/src" --import-path "$B" --output-type=staticlib -o "$B/librt_mem.a" -O2 ;;
    loader) "${CJC}" -p "${ROOT_DIR}/packages/rt_loader/src" --import-path "$B" --output-type=staticlib -o "$B/librt_loader.a" -O2 ;;
    eh) "${CJC}" -p "${ROOT_DIR}/packages/rt_eh/src" --import-path "$B" --output-type=staticlib -o "$B/librt_eh.a" -O2 ;;
    sync) "${CJC}" -p "${ROOT_DIR}/packages/rt_sync/src" --import-path "$B" --output-type=staticlib -o "$B/librt_sync.a" -O2 ;;
    *) echo "unknown pkg $p" >&2; exit 2 ;;
  esac
  echo "built $p"
done
