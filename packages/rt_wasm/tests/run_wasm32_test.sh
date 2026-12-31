#!/usr/bin/env bash
# Link the complete freestanding package with WASI crt1 and libc. No C harness.
# Exercises:
#   1. wasm32-wasi legacy EH (threads=off & threads=on) via Node (WASI + worker_threads).
#   2. Standard Wasm EH try_table/exnref (threads=off & threads=on) via Wasmtime (-W exceptions=y)
#      and/or Node (--experimental-wasm-exnref).
#   3. End-to-end Cangjie `try { throw ... } catch` + rethrow compiled with `cjc --target=wasm32-wasi`
#      linked against the freshly built rt_wasm runtime, verifying `proc_exit(134)` is never called.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CANGJIE_HOME="${CJC_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME or CJC_SDK_DIR}}"
linker="$root/../../scripts/wasm_link.sh"
sysroot="${WASI_SDK_DIR:-$CANGJIE_HOME}/third_party/wasi-sysroot"
node_bin="${NODE_BIN:-${NODE:-node}}"

has_node=0
if command -v "$node_bin" >/dev/null 2>&1; then
    has_node=1
fi
node_has_exnref=0
if [[ "$has_node" == 1 ]] && "$node_bin" --v8-options 2>&1 | grep -q -- '--experimental-wasm-exnref'; then
    node_has_exnref=1
fi

# Locate a Wasmtime binary that supports `-W exceptions=y` (standard try_table/exnref EH).
wasmtime_eh=""
for cand in "${WASMTIME_BIN:-}" "${HOME:-}/.local/wasmtime/wasmtime" "$(command -v wasmtime 2>/dev/null || true)"; do
    if [[ -n "$cand" && -x "$cand" ]] && "$cand" -W help 2>&1 | grep -q 'exceptions\[=y|n\]'; then
        wasmtime_eh="$cand"
        break
    fi
done

if [[ "$has_node" == 0 && -z "$wasmtime_eh" ]]; then
    echo "ERROR: neither Node ($node_bin) nor an exception-capable Wasmtime is available" >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

# Inline Node WASI (+ worker_threads for --shared-memory) runner.
cat > "$work/run_node_wasi.mjs" <<'EOF'
import { readFileSync, writeSync } from 'node:fs';
import { Worker, workerData } from 'node:worker_threads';
import { WASI } from 'node:wasi';

function parseSharedMemLimits(bytes) {
  // Scan Wasm import section (id=2) for memory import limits (flags, min[, max]).
  let i = 8;
  const uleb = () => {
    let v = 0, s = 0;
    while (true) { const b = bytes[i++]; v |= (b & 0x7f) << s; if (!(b & 0x80)) return v; s += 7; }
  };
  while (i < bytes.length) {
    const id = bytes[i++];
    const len = uleb();
    const end = i + len;
    if (id === 2) {
      const count = uleb();
      for (let k = 0; k < count; k++) {
        const modLen = uleb(); i += modLen;
        const fieldLen = uleb(); i += fieldLen;
        const kind = bytes[i++];
        if (kind === 0) { uleb(); }
        else if (kind === 1) { i++; const f = uleb(); uleb(); if (f & 1) uleb(); }
        else if (kind === 2) {
          const flags = uleb();
          const min = uleb();
          const max = (flags & 1) ? uleb() : undefined;
          return { initial: min, maximum: max, shared: Boolean(flags & 2) };
        } else if (kind === 3) { i += 2; }
        else if (kind === 4) { i++; uleb(); }
      }
    }
    i = end;
  }
  return null;
}

if (workerData) {
  const { module, memory, tid, arg } = workerData;
  const wasi = new WASI({ version: 'preview1', args: ['tests.wasm'], env: process.env, returnOnExit: true });
  const { exports } = await WebAssembly.instantiate(module, {
    ...wasi.getImportObject(),
    env: { memory },
    wasi: { 'thread-spawn': () => -1 }
  });
  wasi.initialize({ exports: { memory } });
  try {
    exports.wasi_thread_start(tid, arg);
  } catch (err) {
    writeSync(2, `worker ${tid}: ${err.stack}\n`);
    process.exit(1);
  }
} else {
  const [file, ...args] = process.argv.slice(2);
  const bytes = readFileSync(file);
  const module = await WebAssembly.compile(bytes);
  const memDesc = parseSharedMemLimits(bytes);
  const memory = memDesc?.shared ? new WebAssembly.Memory(memDesc) : null;
  const workers = [];
  let nextTid = 1;
  function spawn(arg) {
    const tid = ++nextTid;
    const worker = new Worker(new URL(import.meta.url), {
      workerData: { module, memory, tid, arg }
    });
    workers.push(new Promise((resolve, reject) => {
      worker.on('error', reject);
      worker.on('exit', code => code ? reject(new Error(`worker ${tid} exit ${code}`)) : resolve());
    }));
    return tid;
  }
  const wasi = new WASI({ version: 'preview1', args: [file, ...args], env: process.env, returnOnExit: true });
  const origWasi = wasi.getImportObject();
  const forbidExit134 = process.env.CJW_FORBID_EXIT_134 === '1';
  const imports = {
    ...origWasi,
    wasi_snapshot_preview1: {
      ...origWasi.wasi_snapshot_preview1,
      proc_exit(code) {
        if (forbidExit134 && code === 134) {
          writeSync(2, 'ERROR: unexpected proc_exit(134) during Wasm EH test\n');
          process.exit(134);
        }
        return origWasi.wasi_snapshot_preview1.proc_exit(code);
      }
    },
    ...(memory ? { env: { memory } } : {}),
    wasi: { 'thread-spawn': memory ? spawn : () => -1 }
  };
  const instance = await WebAssembly.instantiate(module, imports);
  const rc = wasi.start(instance);
  await Promise.all(workers);
  process.exitCode = rc;
}
EOF

for mode in off on; do
    args=(--freestanding --target=wasm32-wasi --cfg="cjw_threads=$mode" -O2 -Woff unused)
    worker_flags=""
    eh_flags="-mexception-handling;-mreference-types"
    # Freestanding tests do not emit the compiler's direct root reference.
    link=(--export=_start --export=__cj_root_top -z stack-size=1048576)
    wt_run=(-W exceptions=y)
    suffix=""
    if [[ $mode == on ]]; then
        args+=(--wasm-threads)
        worker_flags='-matomics;-mbulk-memory'
        eh_flags='-matomics;-mbulk-memory;-mexception-handling;-mreference-types'
        link+=(--shared-memory --import-memory --export-memory --max-memory=67108864 --export=wasi_thread_start)
        wt_run+=(-S threads=y)
        suffix="-threads"
    fi
    lib="$sysroot/lib/wasm32-wasi$suffix"
    if [[ ! -f "$lib/libc.a" ]]; then lib="$sysroot/lib/wasm32-wasip1$suffix"; fi
    echo "wasm32-wasi threads=$mode"
    for unit in worker start; do
        cmake -DARCH=wasm32 -DOS=wasi -DTRIPLE=wasm32-wasip1 "-DCFG=,cjw_threads=$mode" \
            "-DFLAGS=$worker_flags" -DSOURCE="$root/asm/wasm_$unit.cj" \
            -DOUTPUT="$unit.o" -P "$root/../../cmake/GlobalAsm.cmake"
    done
    cmake -DARCH=wasm32 -DOS=wasi -DTRIPLE=wasm32-wasip1 "-DCFG=,cjw_threads=$mode" \
        "-DFLAGS=$eh_flags" -DSOURCE="$root/asm/wasm_eh_jspi.cj" \
        -DOUTPUT="eh_jspi_legacy.o" -P "$root/../../cmake/GlobalAsm.cmake"
    cmake -DARCH=wasm32 -DOS=wasip3 -DTRIPLE=wasm32-wasip1 "-DCFG=,cjw_threads=$mode" \
        "-DFLAGS=$eh_flags" -DSOURCE="$root/asm/wasm_eh_jspi.cj" \
        -DOUTPUT="eh_jspi_std.o" -P "$root/../../cmake/GlobalAsm.cmake"

    "$CANGJIE_HOME/bin/cjc" "${args[@]}" "$root"/*.cj --output-type=staticlib -o tests.a

    # 1. Legacy EH (wasm32-wasi / wasm32-js ABI): link always, execute under Node when available.
    "$linker" "${link[@]}" "$lib/crt1-command.o" tests.a worker.o start.o eh_jspi_legacy.o "$lib/libc.a" -o tests.wasm
    if [[ "$has_node" == 1 ]]; then
        CJW_FORBID_EXIT_134=1 timeout 60 "$node_bin" "$work/run_node_wasi.mjs" tests.wasm A | tee stdout
        grep -Eq '^PASS [1-9][0-9]*$' stdout
    else
        echo "  (Node unavailable; linked tests.wasm, skipping legacy EH execution)"
    fi

    # 2. Standard EH try_table/exnref (wasm32-wasip2 / wasm32-wasip3 ABI):
    #    Execute under Wasmtime (`${wt_run[@]}`) when available (and threads supported),
    #    and under Node (`--experimental-wasm-exnref`) when available.
    "$linker" "${link[@]}" "$lib/crt1-command.o" tests.a worker.o start.o eh_jspi_std.o "$lib/libc.a" -o tests_std.wasm
    ran_std=0
    if [[ -n "$wasmtime_eh" ]]; then
        wt_ok=1
        if [[ "$mode" == "on" ]]; then
            # Wasmtime 51+ removed `-S threads=y`; skip threaded Wasmtime run cleanly if unsupported.
            printf '\000asm\001\000\000\000' > "$work/empty.wasm"
            probe="$("$wasmtime_eh" "${wt_run[@]}" "$work/empty.wasm" 2>&1 || true)"
            if printf '%s\n' "$probe" | grep -qi 'no longer supported\|unknown option'; then
                wt_ok=0
            fi
        fi
        if [[ "$wt_ok" == 1 ]]; then
            echo "wasm32-wasi (standard EH try_table) threads=$mode via $wasmtime_eh"
            timeout 60 "$wasmtime_eh" "${wt_run[@]}" tests_std.wasm A | tee stdout_std
            grep -Eq '^PASS [1-9][0-9]*$' stdout_std
            ran_std=1
        else
            echo "  (Wasmtime $wasmtime_eh does not support -S threads=y; skipping threads=$mode Wasmtime run)"
        fi
    fi
    if [[ "$has_node" == 1 && "$node_has_exnref" == 1 ]]; then
        echo "wasm32-wasi (standard EH try_table) threads=$mode via $node_bin --experimental-wasm-exnref"
        CJW_FORBID_EXIT_134=1 timeout 60 "$node_bin" --experimental-wasm-exnref "$work/run_node_wasi.mjs" tests_std.wasm A | tee stdout_std_node
        grep -Eq '^PASS [1-9][0-9]*$' stdout_std_node
        ran_std=1
    fi
    if [[ "$mode" == "off" && "$ran_std" == 0 && "$has_node" == 0 ]]; then
        echo "ERROR: standard EH execution did not run for threads=off" >&2
        exit 1
    fi
done

# 3. End-to-end Cangjie `try { throw ... } catch` + rethrow + throw-in-static-init test
#    linked against our newly built rt_wasm runtime (requires Node + wasm32_wasi_cjnative std modules).
if [[ "$has_node" == 1 && -d "$CANGJIE_HOME/modules/wasm32_wasi_cjnative" ]]; then
    echo "wasm32-wasi end-to-end Cangjie try/throw/catch + rethrow"
    cmake -S "$root/../.." -B "$work/rt_build" \
        -DCANGJIE_HOME="$CANGJIE_HOME" -DCJCJ_TARGET_PLATFORM=wasm32-wasi \
        -DCJCJ_BUILD_NATIVE=OFF -DCJCJ_BUILD_WASM=ON -DCJCJ_COMPILE_ONLY=ON -DCJW_THREADS=OFF >/dev/null
    cmake --build "$work/rt_build" --target cjcj-runtime-wasm --parallel >/dev/null

    mkdir -p "$work/sdk/runtime/lib/wasm32_wasi_cjnative" "$work/sdk/lib/wasm32_wasi_cjnative"
    for item in "$CANGJIE_HOME"/*; do
        base="$(basename "$item")"
        if [[ "$base" != "runtime" && "$base" != "lib" ]]; then ln -s "$item" "$work/sdk/$base"; fi
    done
    for item in "$CANGJIE_HOME/runtime/lib"/*; do
        base="$(basename "$item")"
        if [[ "$base" != "wasm32_wasi_cjnative" ]]; then ln -s "$item" "$work/sdk/runtime/lib/$base"; fi
    done
    for item in "$CANGJIE_HOME/lib"/*; do
        base="$(basename "$item")"
        if [[ "$base" != "wasm32_wasi_cjnative" ]]; then ln -s "$item" "$work/sdk/lib/$base"; fi
    done
    for item in "$CANGJIE_HOME/lib/wasm32_wasi_cjnative"/*; do
        base="$(basename "$item")"
        if [[ "$base" != "libcangjie-runtime.a" ]]; then ln -s "$item" "$work/sdk/lib/wasm32_wasi_cjnative/$base"; fi
    done
    cp "$work/rt_build/lib/wasm32_wasi_cjnative/libcangjie-runtime.a" "$work/sdk/runtime/lib/wasm32_wasi_cjnative/"
    cp "$work/rt_build/lib/wasm32_wasi_cjnative/libcangjie-runtime.a" "$work/sdk/lib/wasm32_wasi_cjnative/"

    cat > "$work/eh_e2e.cj" <<'EOF'
package eh_e2e

class MyErr <: Exception {
    public init(msg: String) { super(msg) }
}

var gFlag: Int64 = 1
var gFinallyCount: Int64 = 0

func throwBoom(x: Int64): Int64 {
    if (x > 0) {
        throw MyErr("boom")
    }
    return 1
}

// Exercises CJ_MCC_WasmRethrow via an inner unmatched catch + finally.
func rethrowLayer(x: Int64): Int64 {
    try {
        return throwBoom(x)
    } catch (_: IllegalArgumentException) {
        return -1
    } finally {
        gFinallyCount += 1
    }
}

// Exercises throw/catch inside static package initialization (cjw_call_with_cleanup active).
func initCheck(): Int64 {
    try {
        return rethrowLayer(gFlag)
    } catch (e: MyErr) {
        if (e.message == "boom") { return 42 }
        return -2
    }
}

let gInitResult: Int64 = initCheck()

main(): Int64 {
    var caught: Int64 = 0
    try {
        let _ = rethrowLayer(gFlag)
        return 10
    } catch (e: MyErr) {
        if (e.message == "boom") { caught = 99 }
    }
    if (gInitResult == 42 && caught == 99 && gFinallyCount == 2) {
        println("PASS_E2E_EH")
        return 0
    }
    return 1
}
EOF
    CANGJIE_HOME="$work/sdk" "$work/sdk/bin/cjc" --target=wasm32-wasi -O2 "$work/eh_e2e.cj" -o "$work/eh_e2e.wasm"
    CJW_FORBID_EXIT_134=1 timeout 60 "$node_bin" "$work/run_node_wasi.mjs" "$work/eh_e2e.wasm" | tee stdout_e2e
    grep -Eq '^PASS_E2E_EH$' stdout_e2e
fi
