#!/usr/bin/env bash
# Incremental dev build of the cjcj-runtime base archives into a persistent dir.
# Usage: dev_build.sh <build-dir> [pkg...]   (pkgs: asm sys mem obj zgc sched api loader eh sync)
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}}"
CJC="${SDK_DIR}/bin/cjc"
B="$1"; shift
mkdir -p "$B"
for p in "$@"; do
  case "$p" in
    asm)
      asm_build="${ROOT_DIR}/scripts/build_asm.sh"
      for arch in x86_64 aarch64; do
          CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "$arch" "${B}/rt_asm_$arch.o" -DLAYOUT=ON
          CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "cpu_gate_$arch" "${B}/cpu_gate_$arch.o"
      done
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
