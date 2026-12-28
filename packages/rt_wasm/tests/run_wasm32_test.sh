#!/usr/bin/env bash
# Link the complete freestanding package with WASI crt1 and libc. No C harness.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CANGJIE_HOME="${CJC_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME or CJC_SDK_DIR}}"
llvm="$CANGJIE_HOME/third_party/llvm/bin"
sysroot="${WASI_SDK_DIR:-$CANGJIE_HOME}/third_party/wasi-sysroot"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

for mode in off on; do
    args=(--freestanding --target=wasm32-wasi --cfg="cjw_threads=$mode" -O2 -Woff unused)
    worker_flags=()
    # Freestanding tests do not emit the compiler's direct root reference.
    link=(--export=_start --export=__cj_root_top -z stack-size=1048576)
    run=()
    suffix=""
    if [[ $mode == on ]]; then
        args+=(--wasm-threads)
        worker_flags+=(-DCJW_THREADS -matomics -mbulk-memory)
        link+=(--shared-memory --import-memory --export-memory --max-memory=67108864 --export=wasi_thread_start)
        run+=(-S threads=y)
        suffix="-threads"
    fi
    lib="$sysroot/lib/wasm32-wasi$suffix"
    if [[ ! -f "$lib/libc.a" ]]; then lib="$sysroot/lib/wasm32-wasip1$suffix"; fi
    echo "wasm32-wasi threads=$mode"
    "$llvm/clang" --target=wasm32-wasip1 "${worker_flags[@]}" -c "$root/wasm_worker.S" -o worker.o
    "$CANGJIE_HOME/bin/cjc" "${args[@]}" "$root"/*.cj --output-type=staticlib -o tests.a
    "$llvm/wasm-ld" "${link[@]}" "$lib/crt1-command.o" tests.a worker.o "$lib/libc.a" -o tests.wasm
    timeout 60 "${WASMTIME_BIN:-wasmtime}" "${run[@]}" tests.wasm
done
