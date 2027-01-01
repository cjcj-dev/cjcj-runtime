# `cjcj-runtime`

The runtime builds 13 freestanding native packages and a separate Wasm32 package from Cangjie, LLVM IR and target assembly.

## Build

Use a Cangjie SDK with `cjc --freestanding`, a host `std.core`, `cjc-frontend` with `globalAsm` support and matching LLVM tools including `llvm-dis`. Cross-linking also requires the target system libraries. Set `CJCJ_SYSROOT` to the target SDK root when the compiler driver does not already supply it.

```bash
source /path/to/cangjie-sdk/envsetup.sh
cjpm build
```

`cjpm build` runs [`build.cj`](build.cj), which compiles the packages in dependency order, lowers the assembly and links the runtime. cjpm releases that give build scripts an `OUT_DIR` collect the result there. Older releases leave it in `target/cjcj-runtime`. Linux targets optimize all packages together and need the LLVM tools and pass plugin of a cjcj SDK.

To install the libraries, modules and header at a known location:

```bash
CJCJ_INSTALL_PREFIX="$PWD/dist" cjpm build
```

`CMakeLists.txt` only forwards to `build.cj` for callers that have not moved to cjpm yet.

### Linux scheduling

The standalone Linux runtime runs main and spawned tasks on a shared set of OS workers. It uses the process CPU count by default. Set `cjProcessorNum` to a positive worker limit (maximum 256). The monitor, GC driver and GC helpers are separate from this limit. Each managed worker owns one mutator and allocation buffer. Android, OHOS, Darwin and Windows keep their existing startup paths.

The [scheduler tests](packages/rt_sched/README.md) cover work stealing, handshakes and thread lifecycle. The [soundness suite](tests/soundness/run.sh) also exercises managed threads and GC against a freshly built runtime.

### Assembly and native IR

The current freestanding frontend accepts `globalAsm` but omits it from its output. The assembly-only sources live in separate directories so the normal package build can keep using `--freestanding`. For each assembly unit, `build.cj` runs the hosted frontend with `asm_arch` and `asm_os` set to the requested target. It extracts only the LLVM `module asm` block to keep host package metadata and initialization out of target objects.

[`atomics_and_hooks.ll`](packages/rt_asm/src/ir/atomics_and_hooks.ll) implements the native atomics, root slots and callback dispatch. `build.cj` combines this IR with the platform assembly in one object. Clang compiles the combined IR at `-O2` for standalone objects. Linux LTO passes it to `llvm-link` with the freestanding packages before optimization. The Darwin syscall hooks are specific to Mach-O, and the ELF boundary markers ship separately in `cjNativeStartAndEnd.o`.

The `// asm:` markers in `packages/rt_sched/sched_layout.cj` bind scheduler offsets to the register layouts in `packages/rt_asm/src/asm/00_context.cj`. Run `bash packages/rt_asm/tests/run_tests.sh` to check stub symbols, layouts, and register preservation.

### Native outputs

Select a platform with `CJCJ_TARGET_PLATFORM=linux-x64` in the environment or another target listed in `build.cj`. Without it, the script follows the `TARGET` that cjpm passes. Set `CJCJ_COMPILE_ONLY=ON` to build the packages and assembly without linking a shared library.

| Install directory | Contents |
|---|---|
| `lib/<tuple>` | `libcangjie-runtime.a`, `libcangjie-thread.a`, `libcangjie-aio.a` |
| `lib/<tuple>` on ELF | `cjstart.o`, `cjpgo.o`, `cjNativeStartAndEnd.o` for final images |
| `runtime/lib/<tuple>` | Runtime shared library and, on Windows, `libcangjie-runtime.dll.a` |
| `runtime/include` | `Cangjie.h` for C and C++ embedding |
| `modules/<tuple>` | Package metadata in `.cjo` files |

Link the runtime for thread and asynchronous I/O support. The thread and aio archives retain the SDK library names and contain distinct version markers. The runtime owns all code and shared state.

### Wasm32

Use `CJCJ_TARGET_PLATFORM=wasm32-wasi` or `wasm32-js` and add `CJW_THREADS=ON` for shared memory. `build.cj` pairs `--wasm-threads` with `--cfg=cjw_threads=on` and includes the object from `packages/rt_wasm/asm/wasm_worker.cj` in the archive. Threaded applications require the threaded WASI libc, shared memory and a host spawn import (`wasi.thread-spawn` or `env.cjw_thread_spawn`). The compiler supports `wasm32-wasip2` and `wasm32-wasip3` with threads off.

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

The [soundness suite](tests/soundness/run.sh) checks runtime layouts, loader metadata, scheduling, synchronization, GC, reflection, symbol exports and static and shared linkage. Formal models and their runner live in `cjcj-formal`.

The [cross-platform contract](tests/xplat_l0_contract.sh) checks the assembly ABI and compiles the low-level packages for Linux and Darwin on x86-64 and AArch64, and Windows on x86-64. [Windows checks](tests/soundness/run_windows.sh) inspect generated code on Linux. Pass a linked Windows installation prefix to also test DLL initialization with MinGW and Wine.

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
