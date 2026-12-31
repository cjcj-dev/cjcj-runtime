# `cjcj-runtime`

The runtime builds 13 freestanding native packages and a separate Wasm32 package from Cangjie, LLVM IR and target assembly.

## Standalone build

Use a Cangjie SDK with `cjc --freestanding`, a host `std.core`, `cjc-frontend` with `globalAsm` support and matching LLVM tools including `llvm-dis`. Cross-linking also requires the target system libraries. Set `CJCJ_SYSROOT` to the target SDK root when the compiler driver does not already supply it.

```bash
export CANGJIE_HOME=/path/to/cangjie-sdk
bash scripts/build_standalone.sh --build-dir build --install-prefix dist
```

Or directly via CMake:

```bash
cmake -G Ninja -S . -B build -DCANGJIE_HOME="$CANGJIE_HOME"
cmake --build build --parallel
cmake --install build --prefix dist
```

### Linux scheduling

The standalone Linux runtime runs main and spawned tasks on a shared set of OS workers. It uses the process CPU count by default. Set `cjProcessorNum` to a positive worker limit (maximum 256). The monitor, GC driver and GC helpers are separate from this limit. Each managed worker owns one mutator and allocation buffer.

Set `CJCJ_SCHED_MODE=carrier` before startup to use the pthread carrier path. Unset it or set it to `mn` to use the default. Android, OHOS, Darwin and Windows keep their existing startup paths.

Run the [scheduler and GC checks](docs/linux_mn.md) against a standalone installation with the compiler SDK on the path.

```bash
bash tests/standalone/run_mn.sh "dist/runtime/lib/linux_$(uname -m)_cjnative"
```

### Assembly and native IR

The current freestanding frontend accepts `globalAsm` but omits it from its output. The assembly-only sources live in separate directories so the normal package build can keep using `--freestanding`. For each assembly unit, `cmake/GlobalAsm.cmake` runs the hosted frontend with `asm_arch` and `asm_os` set to the requested target. It extracts only the LLVM `module asm` block to keep host package metadata and initialization out of target objects.

[`atomics_and_hooks.ll`](packages/rt_asm/src/ir/atomics_and_hooks.ll) implements the native atomics, root slots and callback dispatch. CMake combines this IR with the platform assembly in one object. Clang compiles the combined IR at `-O2` for standalone objects. Linux LTO passes it to `llvm-link` with the freestanding packages before optimization. The Darwin syscall hooks are specific to Mach-O, and the ELF boundary markers ship separately in `cjNativeStartAndEnd.o`.

The `// asm:` markers in `packages/rt_sched/sched_layout.cj` bind scheduler offsets to the register layouts in `packages/rt_asm/src/asm/00_context.cj`. Run `bash packages/rt_asm/tests/run_tests.sh` to check stub symbols, layouts, and register preservation.

### Native outputs

Select a platform with `-DCJCJ_TARGET_PLATFORM=linux-x64` or another target listed in `CMakeLists.txt`. Set `-DCJCJ_COMPILE_ONLY=ON` to build the packages and assembly without linking a shared library.

| Install directory | Contents |
|---|---|
| `lib/<tuple>` | `libcangjie-runtime.a`, `libcangjie-thread.a`, `libcangjie-aio.a` |
| `lib/<tuple>` on ELF | `cjstart.o`, `cjpgo.o`, `cjNativeStartAndEnd.o` for final images |
| `runtime/lib/<tuple>` | Runtime shared library and, on Windows, `libcangjie-runtime.dll.a` |
| `modules/<tuple>` | Package metadata in `.cjo` files |

Link the runtime for thread and asynchronous I/O support. The thread and aio archives retain the SDK library names and contain distinct version markers. The runtime owns all code and shared state.

### Wasm32

Use `-DCJCJ_TARGET_PLATFORM=wasm32-wasi` or `wasm32-js` and add `-DCJW_THREADS=ON` for shared memory. CMake pairs `--wasm-threads` with `--cfg=cjw_threads=on` and includes the object from `packages/rt_wasm/asm/wasm_worker.cj` in the archive. Threaded applications require the threaded WASI libc, shared memory and a host spawn import (`wasi.thread-spawn` or `env.cjw_thread_spawn`). The compiler supports `wasm32-wasip2` and `wasm32-wasip3` with threads off.

For hosted Wasm telemetry, build a matching SDK overlay from the SDK's
`stdlib/libs/std/runtime` sources and one or more CMake build directories.
Use a new output directory and keep the original SDK and builds in place.

```bash
scripts/prepare_wasm_sdk.py build/sdk /path/to/stdlib/libs/std/runtime build/wasi build/js
export CANGJIE_HOME="$PWD/build/sdk"
"$CANGJIE_HOME/bin/cjc" --target=wasm32-wasi --link-option=--max-memory=33554432 app.cj -o app.wasm
```

The overlay rebuilds both the `std.runtime` archive and its inlineable module
so `getGCFreedSize()` uses the 64-bit `cjw_gc_freed_bytes` entry. The legacy
`CJ_MCC_GetGCFreedSize` entry retains its 32-bit ABI. Recompile applications
that inlined the legacy getter.

Wasm exposes current memory size only. The overlay's linker forwards
`--max-memory=<bytes>` to the runtime for defined and imported memories.
Direct Wasm links can use `scripts/wasm_link.sh` in place of `wasm-ld`.
Without a link-time limit the getter reports 65,535 pages, the largest
whole-page byte count representable by a 32-bit `size_t`. For imported
memory, pass the host's bound at link time.

## Verification on Linux x86-64

```bash
bash scripts/verify_all.sh --sdk "$CANGJIE_HOME"
```

This installs the Linux runtime, checks exported symbols, force-loads all three archives together and compiles the other native targets. It builds both WASI modes and runs the freestanding tests when Wasmtime is available. Run `bash packages/rt_wasm/tests/run_wasm32_test.sh` to require execution of both modes.

`bash tests/soundness/run.sh` runs the Linux regression suite and invokes [the local formal checks](formal/README.md) via `formal/verify_formal.py`. The models and runner in `formal/` keep this check self-contained.

## Package layout

```text
packages/
├── rt_asm/       # Layer 0a: Irreducible CPU context-switch, safepoint, syscall6 & hardware atomics
├── rt_sys/       # Layer 0b: Zero-libc Linux OS PAL bindings (mmap, futex, epoll, clock, TLS)
├── rt_mem/       # Layer 1a: @NoHeapAlloc raw pointers, atomics, intrusive list, spin/futex locks, mmap slab
├── rt_obj/       # Layer 1b: StateWord, BaseObject, MArray, TypeInfo, GCTib, StackMap, EH LSDA
├── rt_loader/    # Layer 1c: ELF64 / CJFileHeaderV2 / MFuncDesc / TypeInfo / reflection metadata
├── rt_zgc/       # Layer 2a: Pure-Cangjie generational ZGC data structures (colored addresses, pages, barriers, mark stacks)
├── rt_zgc_cycle/ # Layer 2b: Generational ZGC collector engine (minor/major cycles, remset, relocation, mutators)
├── rt_sched/     # Layer 3a: M:N CJThread scheduler, Chase-Lev work-stealing deque, Handshake, Safepoint
├── rt_sync/      # Layer 3b: Live pure-Cangjie Mutex, Monitor, MultiConditionMonitor, Future, and Sleep (futex + saferegion)
├── rt_eh/        # Layer 3c: Exception wrapper state, FP/StackMap unwinding, LSDA scan, safepoint SIGSEGV classification
├── rt_api/       # Layer 4:  Acyclic ZRuntimeCallbacks wiring + top-level pure-Cangjie runtime entrypoints
├── rt_diag/      # Runtime diagnostics
├── rt_net/       # Network and socket operations
└── rt_wasm/      # Wasm32:   Pure-Cangjie linear-memory allocator, shadow-stack roots, and mark-sweep GC
```

Supporting standalone build assets:

```text
CMakeLists.txt             # Target and package selection
cmake/                     # Native linking, aliases and symbol checks
src/cjcj_abi_bridge.S      # ELF TLS preservation, versioned signal forwarding and exception transfer
src/local_export.map       # ELF version script closing .dynsym to canonical Cangjie runtime ABI exports
scripts/build_standalone.sh# Ergonomic build + ABI/hygiene verifier (CANGJIE_HOME-only)
scripts/verify_all.sh      # Cross-compilation, archive checks and WASI tests
```

## Architecture & Design Documents

| Document | Scope |
|---|---|
| [`docs/DESIGN.md`](./docs/DESIGN.md) | Runtime entrypoint inventory, shared ABI truth tables, layered package architecture (L0–L4), and pure-Cangjie lowering |
| [`docs/L0_L1_SUBSTRATE.md`](./docs/L0_L1_SUBSTRATE.md) | Layer 0/1 bare-metal substrate (`rt_asm`, `rt_sys`, `rt_mem` raw pointers, atomics, spin/futex locks) |
| [`docs/COMPILER_PREREQS.md`](./docs/COMPILER_PREREQS.md) | Audit of `cjcj` & `cjcj-llvm` freestanding compiler primitives (`@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrierRec`, `--freestanding`) |
| [`docs/STDLIB_FFI_MAP.md`](./docs/STDLIB_FFI_MAP.md) | `std.*` runtime/FFI inventory and pure-Cangjie ABI migration map |
