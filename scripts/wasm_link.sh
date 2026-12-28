#!/usr/bin/env bash
# Forward the final module limit to rt_wasm without growing linear memory.
# An SDK overlay puts this script next to wasm-ld.real. It also works as
# a standalone driver with CANGJIE_HOME pointing to an unmodified SDK.
set -euo pipefail
bin="$(dirname "$0")"
if [[ ! -x "$bin/wasm-ld.real" ]]; then
    bin="${CANGJIE_HOME:?Set CANGJIE_HOME}/third_party/llvm/bin"
fi
ld="$bin/wasm-ld.real"
if [[ ! -x "$ld" ]]; then ld="$bin/wasm-ld"; fi
limit=""
flags=()
for arg in "$@"; do
    case "$arg" in
        --max-memory=*) limit="${arg#*=}" ;;
        --shared-memory) flags=(-matomics -mbulk-memory) ;;
    esac
done
if [[ -z "$limit" ]]; then exec "$ld" "$@"; fi
if [[ ! "$limit" =~ ^([0-9]+|0[xX][0-9a-fA-F]+)$ ]]; then
    echo "Invalid --max-memory value $limit" >&2
    exit 1
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
"$bin/clang" --target=wasm32-wasip1 "${flags[@]}" -x assembler -c -o "$tmp/limit.o" - <<ASM
.globl cjw_memory_max_pages
cjw_memory_max_pages:
    .functype cjw_memory_max_pages () -> (i32)
    i32.const $((limit / 65536))
    end_function
ASM
"$ld" "$@" "$tmp/limit.o"
