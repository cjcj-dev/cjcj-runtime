#!/usr/bin/env bash
# Link real wasm32-js programs against a built runtime and run them on a plain "cj" host.
# No module may import wasi_snapshot_preview1.
# Usage: run_wasm32_js_test.sh <CMake build with CJW_THREADS=OFF> [build with CJW_THREADS=ON]
set -euo pipefail
export CANGJIE_HOME="${CJC_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME or CJC_SDK_DIR}}"
node_bin="${NODE_BIN:-${NODE:-node}}"
nm="$CANGJIE_HOME/third_party/llvm/bin/llvm-nm"
ar="$CANGJIE_HOME/third_party/llvm/bin/llvm-ar"
tuple=wasm32_js_cjnative
builds=()
for build in "${@:?Pass a wasm32-js build directory}"; do builds+=("$(cd "$build" && pwd)"); done
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

# Every definition in __wasilibc_real.o must come from the runtime. One missing symbol
# would link that object, and its imports, into some program.
suffix=""
for build in "${builds[@]}"; do
    lib="$CANGJIE_HOME/third_party/wasi-sysroot/lib/wasm32-wasi$suffix"
    [[ -f "$lib/libc.a" ]] || lib="$CANGJIE_HOME/third_party/wasi-sysroot/lib/wasm32-wasip1$suffix"
    "$ar" p "$lib/libc.a" __wasilibc_real.o > real.o
    "$nm" --defined-only -g real.o | awk '{print $NF}' | sort -u > want
    "$nm" --defined-only -g "$build/runtime/lib/$tuple/libcangjie-runtime.a" | awk 'NF == 3 {print $3}' | sort -u > have
    [[ -s want ]]
    missing="$(comm -23 want have)"
    [[ -z "$missing" ]] || { echo "ERROR: preview1 entry points not replaced: $missing" >&2; exit 1; }
    echo "PASS preview1 layer replaced libc=wasm32-wasi$suffix ($(wc -l < want) symbols)"
    suffix="-threads"
done

# Overlay the runtime on the SDK without changing the SDK.
mkdir -p sdk/runtime/lib
for item in "$CANGJIE_HOME"/*; do
    [[ "${item##*/}" == runtime ]] || ln -s "$item" "sdk/${item##*/}"
done
for item in "$CANGJIE_HOME"/runtime/lib/*; do
    [[ "${item##*/}" == "$tuple" ]] || ln -s "$item" "sdk/runtime/lib/${item##*/}"
done
ln -s "${builds[0]}/runtime/lib/$tuple" "sdk/runtime/lib/$tuple"

cat > host.mjs <<'EOF'
import { readFileSync, writeSync, readSync } from 'node:fs';
const [file, ...args] = process.argv.slice(2);
const module = new WebAssembly.Module(readFileSync(file));
const imports = WebAssembly.Module.imports(module);
const names = imports.map(i => `${i.module}.${i.name}`);
writeSync(2, `${file} imports: ${JSON.stringify(names)}\n`);
if (imports.some(i => i.module !== 'cj')) throw new Error('import outside the cj module');
let memory;
const bytes = (ptr, len) => new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0);
const strings = list => {
  const data = list.map(s => new TextEncoder().encode(s));
  return [() => data.length, i => data[i]?.length ?? -28,
    (i, ptr) => { if (!data[i]) return -28; bytes(ptr, data[i].length).set(data[i]); return data[i].length; }];
};
const [args_count, args_len, args_read] = strings([file, ...args]);
const [env_count, env_len, env_read] = strings(['CJ_JS_HOST=yes']);
const calls = {};
let wallReads = 0;
const fail = (name, fields) => { throw Object.assign(new Error(name), fields); };
const cj = {
  // Accept a few bytes at a time so that the guest must handle partial writes.
  write: (fd, ptr, len) => fd === 1 || fd === 2 ? writeSync(fd, bytes(ptr, Math.min(len, 7))) : -8,
  read: (fd, ptr, cap) => fd === 0 ? readSync(0, bytes(ptr, cap)) : -8,
  // For pollstep, every wall clock read is one second behind the previous one.
  clock_wall_ns: () => BigInt(Date.now()) * 1000000n - (file === 'pollstep.wasm' ? BigInt(wallReads++) * 1000000000n : 0n),
  clock_mono_ns: () => BigInt(Math.floor(performance.now() * 1e6)),
  random_fill: (ptr, len) => { crypto.getRandomValues(bytes(ptr, len)); return 0; },
  sleep_ms: ms => { if (ms > 0n) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, Number(ms)); return 0; },
  exit: code => fail('PROC_EXIT', { exitCode: code }),
  panic: (ptr, len) => fail('GUEST_PANIC', { detail: new TextDecoder().decode(bytes(ptr, len)) }),
  args_count, args_len, args_read, env_count, env_len, env_read
};
for (const [name, fn] of Object.entries(cj)) cj[name] = (...a) => { calls[name] = (calls[name] ?? 0) + 1; return fn(...a); };
const { exports } = new WebAssembly.Instance(module, { cj });
memory = exports.memory;
let code = 0;
try {
  exports.__wasm_call_ctors();
  exports.CJ_MRT_CjRuntimeInit();
  exports.CJ_MRT_PreInitializePackage(0);
  code = exports._start() ?? 0;
} catch (error) {
  if (error.message !== 'PROC_EXIT') throw error;
  code = error.exitCode;
}
writeSync(2, `${file} calls: ${JSON.stringify(calls)}\n`);
process.exitCode = code;
EOF

cat > empty.cj <<'EOF'
main() {}
EOF

cat > hello.cj <<'EOF'
main() { println("hello from cj host") }
EOF

cat > random.cj <<'EOF'
import std.random.*
main(): Int64 {
    let r = Random()
    let a = r.nextUInt64(); let b = r.nextUInt64(); let c = Random().nextUInt64()
    if (a == b && b == c) { return 1 }
    println("random ok"); return 0
}
EOF

cat > time.cj <<'EOF'
import std.time.*
main(): Int64 {
    let start = MonoTime.now(); let year = DateTime.now().year
    sleep(Duration.millisecond * 30)
    let d = MonoTime.now() - start
    if (year < 2024 || d < Duration.millisecond * 29 || d > Duration.second * 5) { println("bad ${year} ${d}"); return 1 }
    println("time ok"); return 0
}
EOF

cat > spawn.cj <<'EOF'
main(): Int64 {
    let f = spawn { => sleep(Duration.millisecond * 5); 41 }
    let v = f.get() + 1
    println("spawn ${v}"); return if (v == 42) { 0 } else { 1 }
}
EOF

cat > env.cj <<'EOF'
import std.env.*
main(args: Array<String>): Int64 {
    println("args ${args.size} ${args[0]} env ${getVariable("CJ_JS_HOST") ?? "none"}")
    exit(7)
}
EOF

cat > stdio.cj <<'EOF'
import std.env.*
foreign func open(path: CString, flags: Int32, mode: Int32): Int32
foreign func close(fd: Int32): Int32
foreign func isatty(fd: Int32): Int32
foreign func lseek(fd: Int32, off: Int64, whence: Int32): Int64
foreign func unlink(path: CString): Int32
foreign func rename(a: CString, b: CString): Int32
foreign func mkdir(path: CString, mode: UInt32): Int32
foreign func usleep(us: UInt32): Int32
foreign func getentropy(buf: CPointer<UInt8>, len: UIntNative): Int32
foreign func fflush(f: CPointer<Unit>): Int32
foreign func puts(s: CString): Int32
main(): Int64 {
    let line = getStdIn().readln() ?? "eof"
    getStdErr().writeln("to stderr")
    unsafe {
        let p = LibC.mallocCString("/nope"); let q = LibC.mallocCString("via libc")
        var e: UInt8 = 0
        let bad = open(p, 0, 0) != -1 || unlink(p) != -1 || rename(p, p) != -1 || mkdir(p, 0) != -1 || close(9) != -1 || lseek(1, 0, 0) != -1
        if (bad || isatty(1) != 1 || usleep(2000) != 0 || getentropy(inout e, 1) != 0) { println("bad libc"); return 1 }
        puts(q); fflush(CPointer<Unit>())
        LibC.free(p); LibC.free(q)
    }
    println("stdin ${line}"); return 0
}
EOF

cat > pollstep.cj <<'EOF'
foreign func __wasi_clock_time_get(id: UInt32, precision: UInt64, out: CPointer<UInt64>): UInt32
foreign func __wasi_poll_oneoff(subs: CPointer<UInt64>, events: CPointer<UInt64>, count: UInt32, ready: CPointer<UInt32>): UInt32
main(): Int64 {
    var now = 0u64; var ready = 9u32
    var sub = VArray<UInt64, $6>(repeat: 0); var event = VArray<UInt64, $4>(repeat: 0)
    unsafe {
        if (__wasi_clock_time_get(0, 0, inout now) != 0) { return 1 }
        // An absolute wall clock deadline that passes while the clock steps back.
        sub[0] = 77; sub[3] = now + 5000000; sub[5] = 1
        if (__wasi_poll_oneoff(inout sub, inout event, 1, inout ready) != 0) { return 2 }
    }
    println("ready ${ready} userdata ${event[0]}"); return 0
}
EOF

# name, expected exit code, expected stdout
check() {
    local name="$1" want_rc="$2" want="$3" rc=0
    CANGJIE_HOME="$work/sdk" "$work/sdk/bin/cjc" --target=wasm32-js -Woff all "$name.cj" -o "$name.wasm"
    printf 'line one\n' | timeout 60 "$node_bin" host.mjs "$name.wasm" first > "$name.out" 2> "$name.err" || rc=$?
    if [[ "$rc" != "$want_rc" || "$(cat "$name.out")" != "$want" ]]; then
        echo "ERROR: $name exited with $rc" >&2
        cat "$name.out" "$name.err" >&2
        exit 1
    fi
    # Show the import list as evidence. The host already rejected any other module.
    grep ' imports: ' "$name.err"
    echo "PASS wasm32-js $name"
}
check empty 0 ""
check hello 0 "hello from cj host"
check random 0 "random ok"
check time 0 "time ok"
check spawn 0 "spawn 42"
check env 7 "args 1 first env yes"
check stdio 0 $'via libc\nstdin line one'
grep -qx 'to stderr' stdio.err
check pollstep 0 "ready 1 userdata 77"

if [[ "${#builds[@]}" -gt 1 ]]; then
    # The SDK has no std built with atomics for wasm32-js. Link libc entry points instead.
    exports=()
    for name in printf fopen opendir stat unlink rename read poll clock_gettime nanosleep getentropy getenv \
        pthread_create sched_yield exit; do exports+=("--export=$name"); done
    "$CANGJIE_HOME/third_party/llvm/bin/wasm-ld" --no-entry --fatal-warnings --shared-memory --import-memory \
        --max-memory=33554432 "${exports[@]}" "${builds[1]}/runtime/lib/$tuple/libcangjie-runtime.a" "$lib/libc.a" -o threads.wasm
    "$node_bin" -e '
        const module = new WebAssembly.Module(require("fs").readFileSync("threads.wasm"));
        const imports = WebAssembly.Module.imports(module).map(i => `${i.module}.${i.name}`);
        console.log(`threads.wasm imports: ${JSON.stringify(imports)}`);
        if (imports.some(name => name.startsWith("wasi"))) process.exit(1);'
    echo "PASS wasm32-js threads link"
fi
