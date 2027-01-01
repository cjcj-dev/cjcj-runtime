# `rt_wasm` — Pure-Cangjie Wasm32 Runtime

`rt_wasm` implements the Wasm32 linear-memory runtime in zero-allocation Cangjie, covering the segregated linear-memory allocator, shadow root stack, Stop-the-World Mark-Sweep collector, `WeakRef` clearing, post-STW finalizer queue, runtime `TypeInfo` instantiation, exception handling, WASI/JSPI reactor support, and optional Wasm shared-memory threads (`CJW_THREADS=ON`).

## Module Inventory

| File | Role |
|---|---|
| [`wasm_heap.cj`](./wasm_heap.cj) | Linear-memory arena, 29 segregated size classes (`16..2048` B), 4 KiB block 4-level bitmap run allocator, `I-SLACK` interior-pointer safety, `NewObject` / `NewArray*` allocation |
| [`wasm_roots.cj`](./wasm_roots.cj) | Shadow root stack (`__cj_root_top`, `CjwRootFrame`, `CjwFrameRanges`), static root tables, JSPI suspended chains, generational host handles |
| [`wasm_gc.cj`](./wasm_gc.cj) | Iterative STW Mark-Sweep collector, `GCTib` traversal, `WeakRef` clearing, post-STW `pendingFinalizers` drain, heap verifier |
| [`wasm_typeinfo.cj`](./wasm_typeinfo.cj) | Runtime generic `TypeInfo` instantiation, subtype/tuple checks, interface method tables, package-init state machine |
| [`wasm_threads.cj`](./wasm_threads.cj) | Multi-threaded Wasm atomics (`memory.atomic.wait32`/`notify`), stop-the-world safepoints, monitor/mutex/condition primitives |
| [`wasm_eh_reactor_jspi.cj`](./wasm_eh_reactor_jspi.cj) | Wasm exception handling, reactor lifecycle (`_initialize` / `cjw_reactor_call` / `cjw_reactor_dispose`), JSPI fiber suspension |
| [`wasm_js_host.cj`](./wasm_js_host.cj) | JavaScript host shim implementing `__wasi_*` without importing `wasi_snapshot_preview1` |
| [`wasm_wasip3.cj`](./wasm_wasip3.cj) | WASI Preview 3 asynchronous host bindings |
| [`wasm_alloc_test.cj`](./wasm_alloc_test.cj) | Executable unit test suite covering allocator, root walk, GC, `WeakRef`, finalizers, `TypeInfo`, fibers, and threads |

## Wasm32 Binary ABI Mapping

All guest addresses are 32-bit Wasm linear memory offsets (`UInt32`):

| ABI Structure / Constant | Value / Layout | `rt_wasm` Symbol |
|---|---|---|
| Object header | 8 B (`TypeInfo*` @ `+0` (4 B), pad @ `+4` (4 B)) | `CJW_OBJECT_HEADER_SIZE = 8u32` |
| `RawArray` header | 16 B (`TypeInfo*` @ `+0`, `Int64 length` @ `+8`, elements @ `+16`) | `CJW_ARRAY_LENGTH_OFFSET = 8u32`, `CJW_ARRAY_HEADER_SIZE = 16u32` |
| `TypeInfo` (32-bit) | 56 B (`kind@4`, `flag@5`, `fieldNum@6`, `size@8`, `gctib@12`, `typeArgNum@21`, `offsets@24`, `sourceGeneric@28`, `fields@36`, `super@40`) | `CJW_TI_*_OFFSET`, `CJW_TI_STRUCT_SIZE = 56u32` |
| `TypeTemplate` (32-bit) | 36 B (`finalizer@20`) | `CJW_TT_FINALIZER_OFFSET = 20u32`, `CJW_TT_STRUCT_SIZE = 36u32` |
| `GCTib` (32-bit) | `{ u32 nBytes; u8 bits[]; }`, LSB-first, 4 B per bit | `CJW_GCTIB_SLOT_BYTES = 4u32`, `visitGCTibEx` |
| Heap geometry | 64 KiB Wasm pages, 1 MiB default chunks, 4 KiB blocks, 8 B granules, 29 size classes | `CJW_WASM_PAGE`, `CJW_BLOCK_BYTES`, `CJW_GRANULE`, `CJW_NCLASSES = 29u32` |

## Zero-Allocation Invariant

Runtime functions in `rt_wasm` carry `@NoHeapAlloc`, `@NoStackGrow`, and `@OverflowWrapping`, avoiding managed heap allocation, closures, boxing, and exceptions across the collector and allocator paths.

## Building & Testing

Run from the repository root with the [SDK environment](../../README.md#build) loaded. Use an SDK with the WASI sysroot and Wasm standard libraries, and Node.js for the JavaScript host.

```bash
CJCJ_TARGET_PLATFORM=wasm32-wasi cjpm build --target-dir target/wasi
bash packages/rt_wasm/tests/run_wasm32_test.sh

CJCJ_TARGET_PLATFORM=wasm32-js CJW_THREADS=OFF CJCJ_INSTALL_PREFIX="$PWD/target/js" cjpm build --target-dir target/js-build
bash packages/rt_wasm/tests/run_wasm32_js_test.sh target/js
```

To test shared memory, build `wasm32-js` again with `CJW_THREADS=ON` and separate install and target directories. Pass the threaded install directory as the second argument to the JavaScript runner.

## `wasm32-js` Host Layer

`wasm32-js` modules import only from `cj`, plus `env.memory` and `env.cjw_thread_spawn` with shared memory, and never import `wasi_snapshot_preview1`. `wasm_js_host.cj` and `asm/wasm_js_host.cj` define the `__wasi_*` functions of wasi-libc's `__wasilibc_real.o`; linking the runtime archive before `-lc` keeps that object out of the module. Only descriptors 0 to 2 exist, and file system calls fail. `cj.exit` terminates execution by throwing; if guest code catches that exception and exits again, the first exit code is preserved.
