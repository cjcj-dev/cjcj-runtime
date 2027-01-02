# cjcj-runtime

[cjcj-runtime](https://github.com/cjcj-dev/cjcj-runtime) provides memory management, task scheduling, exception handling and platform services for programs compiled with [cjcj](https://github.com/cjcj-dev/cjcj). The [14 runtime packages](#package-layout) comprise 13 freestanding native packages and a separate Wasm32 runtime, `rt_wasm`.

[Project documentation](https://cjcj.dev) · [Embedding API](include/Cangjie.h) · [License](LICENSE)

## Build

Activate a cjcj SDK with `cjpm`, `cjc --freestanding`, the host `std.core` module, a `globalAsm`-capable `cjc-frontend` and matching LLVM tools, including `llvm-dis`. Run from the repository root:

```bash
cjpm build
```

[`build.cj`](build.cj) compiles the selected packages in dependency order, lowers the assembly and stages the runtime in `OUT_DIR` (default: `target/cjcj-runtime`). Linux builds enable link-time optimization by default and use the SDK's LLVM pass plugin. [CMake](CMakeLists.txt) invokes the same build script.

To install the libraries, modules and header at a known location:

```bash
CJCJ_INSTALL_PREFIX="$PWD/dist" cjpm build
```

For cross builds, provide the target system libraries and set `CJCJ_SYSROOT` if the compiler does not supply a sysroot. Select a platform such as `CJCJ_TARGET_PLATFORM=linux-x64` or specify a triple with `CJCJ_TARGET_TRIPLE`. Otherwise, the script uses cjpm's `TARGET`, falling back to the host.

### Linux scheduling

The standalone Linux runtime runs `main` and spawned tasks on a shared pool of OS threads. The worker count defaults to the process CPU count. Set `cjProcessorNum` to request a positive worker count, capped at 256. The monitor, GC driver and GC helpers run separately.

The [scheduler tests](packages/rt_sched/README.md) cover work stealing, handshakes and thread lifecycle. The [soundness suite](tests/soundness/run.sh) also exercises managed threads and GC against a freshly built runtime.

### Assembly and native IR

`build.cj` compiles the Cangjie packages with `--freestanding`. It lowers assembly-only sources with the host frontend, setting `asm_arch` and `asm_os` for the target. Extracting only the LLVM `module asm` block keeps host package metadata and initialization out of target objects.

[`atomics_and_hooks.ll`](packages/rt_asm/src/ir/atomics_and_hooks.ll) implements native atomics, root slots and callback hooks. Linux builds with link-time optimization pass this IR and the platform assembly to `llvm-link` alongside the freestanding packages.

The `// asm:` markers in `packages/rt_sched/sched_layout.cj` bind scheduler offsets to the register layouts in `packages/rt_asm/src/asm/00_context.cj`. Run `bash packages/rt_asm/tests/run_tests.sh` to check stub symbols, layouts, and register preservation.

### Native outputs

The install paths below use the target directory name from `build.cj`, such as `linux_x86_64_cjnative`. Set `CJCJ_COMPILE_ONLY=ON` to compile native packages and assembly without linking the runtime libraries.

| Install directory | Contents |
|---|---|
| `lib/<tuple>` | `libcangjie-runtime.a`, `libcangjie-thread.a`, `libcangjie-aio.a` and `cjstart.o` |
| `lib/<tuple>` on ELF | `cjpgo.o` and `cjNativeStartAndEnd.o` for final images |
| `lib/<tuple>` on Windows | `cjstartdllentry.o` for DLL startup |
| `runtime/lib/<tuple>` | Runtime shared library and, on Windows, `libcangjie-runtime.dll.a` |
| `runtime/include` | `Cangjie.h` for C and C++ embedding |
| `modules/<tuple>` | Package metadata in `.cjo` files |

Link `libcangjie-runtime` for thread and asynchronous I/O support. The `thread` and `aio` archives contain distinct version markers; the implementations and shared state live in the runtime.

### Wasm32

Set `CJCJ_TARGET_PLATFORM` to `wasm32-wasi`, `wasm32-wasip2`, `wasm32-wasip3` or `wasm32-js`. The build combines `rt_wasm` and its assembly objects into `libcangjie-runtime.a` under both `lib/<tuple>` and `runtime/lib/<tuple>`.

For shared memory on `wasm32-wasi` or `wasm32-js`, set `CJW_THREADS=ON`. Threaded applications require a threaded WASI libc, shared memory and a host spawn import (`wasi.thread-spawn` or `env.cjw_thread_spawn`). Leave threads off for `wasm32-wasip2` and `wasm32-wasip3`.

See [Wasm32 build and test commands](packages/rt_wasm/README.md#building--testing) for WASI and JavaScript.

Wasm exposes current memory size only. For direct links, use
[`scripts/wasm_link.sh`](scripts/wasm_link.sh) in place of `wasm-ld` to forward
`--max-memory=<bytes>` to the runtime for defined and imported memories.
Without a link-time limit the getter reports 65,535 pages, the largest
whole-page byte count representable by a 32-bit `size_t`. For imported
memory, pass the host's bound at link time.

## Verification on Linux x86-64

```bash
bash tests/soundness/run.sh
bash tests/xplat_l0_contract.sh
```

The [soundness suite](tests/soundness/run.sh) checks runtime layouts, loader metadata, scheduling, synchronization, GC, reflection, symbol exports and static and shared linkage.

The [cross-platform contract](tests/xplat_l0_contract.sh) checks the assembly ABI and compiles the low-level packages for Linux and Darwin on x86-64 and AArch64, and Windows on x86-64. [Windows checks](tests/soundness/run_windows.sh) inspect generated code on Linux. Pass a linked Windows installation prefix to also test DLL initialization with MinGW and Wine.

## Package layout

| Package | Responsibility |
| --- | --- |
| [`rt_asm`](packages/rt_asm/) | Context switches, safepoint stubs, system calls and atomic operations |
| [`rt_sys`](packages/rt_sys/) | Platform interfaces for virtual memory, clocks, threads and I/O polling |
| [`rt_mem`](packages/rt_mem/) | Raw memory access, intrusive lists, locks and slab allocation |
| [`rt_obj`](packages/rt_obj/) | Object and array layouts, type metadata, stack maps and exception tables |
| [`rt_loader`](packages/rt_loader/) | Module registration and lookup of function, type and reflection metadata |
| [`rt_zgc`](packages/rt_zgc/) | Generational ZGC addresses, pages, barriers and mark stacks |
| [`rt_sched`](packages/rt_sched/) | Task scheduling, work stealing, handshakes and safepoints |
| [`rt_zgc_cycle`](packages/rt_zgc_cycle/) | Minor and major collections, remembered sets and relocation |
| [`rt_sync`](packages/rt_sync/) | Mutexes, monitors, futures and sleep operations |
| [`rt_eh`](packages/rt_eh/) | Exception handling, stack unwinding and handler lookup |
| [`rt_api`](packages/rt_api/) | Native runtime entry points and collector callbacks |
| [`rt_diag`](packages/rt_diag/) | Diagnostic output and CPU sampling |
| [`rt_net`](packages/rt_net/) | Stream and datagram sockets, I/O readiness and scheduler integration |
| [`rt_wasm`](packages/rt_wasm/) | Wasm32 linear memory, shadow-stack roots and mark-sweep collection |
