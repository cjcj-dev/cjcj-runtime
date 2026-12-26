# `cjcj-runtime`

Independent pure-Cangjie runtime repository (`https://github.com/cjcj-dev/cjcj-runtime`) for Cangjie (`cjcj`), implementing all 12 runtime packages (11 native freestanding packages + Wasm32 `rt_wasm`) with minimal target assembly and zero C++ source files.

## Standalone Build (Requires Only `CANGJIE_HOME`)

`cjcj-runtime` builds standalone using any Cangjie `v0.0.8+` SDK (`cjc --freestanding`) pointed to by the standard `CANGJIE_HOME` environment variable (no legacy `CJW_*` or `CJCJ_SELFHOST_CJC` variables):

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

### Build Outputs

| Target | Outputs | Purpose |
|---|---|---|
| `cjcj-runtime-selfhost` | `lib/libcjcj-runtime-selfhost.a`, `modules/rt_*.cjo` (all 11 native packages) | Drop-in pure-Cangjie selfhost archive & `.cjo` modules for `cangjie-runtime` (`CJCJ_SELFHOST_RUNTIME=ON`) cutover builds |
| `cjcj-runtime-wasm` | `lib/librt_wasm.a`, `modules/wasm32/rt_wasm.cjo` | Pure-Cangjie Wasm32 linear-memory allocator & mark-sweep GC (`--target=wasm32-wasi` or `wasm32-js`) |
| `cjcj-runtime-standalone-static` | `lib/libcangjie-runtime.a` | Standalone pure-Cangjie static runtime archive (all 11 native packages + thin `.S` asm, 0 C++ files) |
| `cjcj-runtime-standalone-shared` | `lib/libcangjie-runtime.so` | Standalone pure-Cangjie shared runtime library linked with `src/local_export.map` (0 C++ files, `_Z*` = 0, `MCC_*` = 0) |

### CMake Options

- `CANGJIE_HOME` (required): Path to Cangjie SDK (`v0.0.8+`) providing `bin/cjc`.
- `CJCJ_BUILD_NATIVE` (`ON`): Build all 11 native packages (`rt_asm..rt_api`) + `libcjcj-runtime-selfhost.a` + standalone `libcangjie-runtime.{so,a}`.
- `CJCJ_BUILD_WASM` (`ON`): Build Wasm32 `rt_wasm` (`librt_wasm.a` + `rt_wasm.cjo`).
- `CJCJ_WASM_TARGET` (`wasm32-wasi`): Target triple for `rt_wasm` (`wasm32-wasi`, `wasm32-js`, etc.).
- `CJCJ_TARGET_ARCH` (host arch): Native ELF target architecture (`x86_64` or `aarch64`).

## Full Verification Suite

```bash
CANGJIE_HOME=/path/to/cangjie-sdk bash scripts/verify_all.sh
```

Compiles all native runtime packages and `rt_wasm`, enforces the zero-allocation disassembly audit and pure-Cangjie ABI export guard (0 non-bootstrap `@C` wrappers, 17/17 canonical `_CN6rt_obj*` exports, 0 `.c`/`.cpp` files across all native packages), and runs the unit and L0→L4 end-to-end test suites.

## 12-Package Layout

```text
packages/
├── rt_asm/       # Layer 0a: Irreducible CPU context-switch, safepoint, syscall6 & hardware atomics (<300 LOC/arch)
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
└── rt_wasm/      # Wasm32:   Pure-Cangjie linear-memory allocator, shadow-stack roots, and mark-sweep GC
```

Supporting standalone build assets:

```text
CMakeLists.txt             # Top-level standalone CMake build (native 11-pkg + rt_wasm + standalone libcangjie-runtime.{so,a})
src/cjcj_abi_bridge.S      # Minimal freestanding _CGP* package lifecycle return stubs + internal atomic/TI placeholders
src/local_export.map       # ELF version script closing .dynsym to canonical Cangjie runtime ABI exports
scripts/build_standalone.sh# Ergonomic build + ABI/hygiene verifier (CANGJIE_HOME-only)
scripts/verify_all.sh      # Full package compilation, zero-alloc disassembly audit, and runtime test harness
```

## Architecture & Design Documents

| Document | Scope |
|---|---|
| [`DESIGN.md`](./DESIGN.md) | Runtime entrypoint inventory, shared ABI truth tables, layered package architecture (L0–L4), and pure-Cangjie lowering |
| [`docs/L0_L1_SUBSTRATE.md`](./docs/L0_L1_SUBSTRATE.md) | Layer 0/1 bare-metal substrate (`rt_asm`, `rt_sys`, `rt_mem` raw pointers, atomics, spin/futex locks) |
| [`COMPILER_PREREQS.md`](./COMPILER_PREREQS.md) | Audit of `cjcj` & `cjcj-llvm` freestanding compiler primitives (`@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrierRec`, `--freestanding`) |
| [`STDLIB_FFI_MAP.md`](./STDLIB_FFI_MAP.md) | `std.*` runtime/FFI inventory and pure-Cangjie ABI migration map |
