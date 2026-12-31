# `rt_wasm` — Pure-Cangjie Self-Hosted Wasm32 Runtime PoC (Stage A)

`rt_wasm` is the **first compiling and executable pure-Cangjie runtime PoC** for `cjcj-runtime`, porting the Wasm32 linear-memory managed heap, shadow root stack, non-moving Stop-the-World Mark-Sweep collector, `WeakRef` clearing, post-STW finalizer queue, runtime `GCTib` derivation, and heap verifier from `runtime/src/wasm/` into zero-allocation Cangjie.

## 1. Module Inventory

| File | LOC / Role | C Reference Anchor (`wt_007_rt_int/runtime/src/wasm/`) |
|---|---|---|
| [`wasm_heap.cj`](./wasm_heap.cj) | Linear-memory arena, ObjectModel offsets, 29 segregated size classes, 4 KiB block 4-level bitmap run allocator (`TakeRun`/`ReleaseRun` with left+right coalescing), `cjw_heap_alloc` + `I-SLACK`, `cjw_mcc_NewObject`/`NewArray*` | `CjWasmHeap.c:13-636`, `CjWasmObjectModel.h:9-60`, `CjWasmRuntime.c:34-86`, `CjWasmRuntime.h:14-60` |
| [`wasm_roots.cj`](./wasm_roots.cj) | Shadow root stack (`__cj_root_top`, `CjwRootFrame`, `CjwFrameRanges` byte-window scan), `MarkFrameWord` (interior + one-past `I-SLACK` via `kClassDivMagic`), static root tables, internal root slots, JSPI suspended chains, generational host handles | `CjWasmHeap.h:27-76`, `CjWasmHeap.c:640-683, 1000-1080`, `CjWasmJspi.c:101-200`, `CjWasmHandles.c:6-149` |
| [`wasm_gc.cj`](./wasm_gc.cj) | Iterative STW Mark-Sweep GC, `CheckHeaderAndIsLeaf`, `VisitGCTibEx` (4-byte slots, `skipSlot0`), `TraceArray` (ref + struct-with-ref + prim), runtime `EnsureGCTib`, two-phase `ClearWeakRefs`, post-STW `pendingFinalizers` queue + `g_drainingObj` pinning, `Sweep` (`0xDB` poison + bitmap swap), `cjw_gc_verify_heap` | `CjWasmHeap.c:686-1463`, `CjWasmHeap.h:97-175` |
| [`wasm_alloc_test.cj`](./wasm_alloc_test.cj) | 11-scenario executable test suite (76 assertions) exercising every allocator, root-walk, GC, `WeakRef`, finalizer, derived `GCTib`, verifier, high size-class (`23..28`), array-overflow, and integrity-check invariant | `CjWasmHeap.c` & `CjWasmRuntime.c` contracts |

## 2. Verified 1:1 Wasm32 Binary ABI Mapping

All guest addresses are genuine 32-bit Wasm linear memory offsets (`UInt32 = WasmPtr`), so every struct offset, 4-byte reference slot, and page-directory index (`addr >> 16`) matches the real `wasm32-wasi` target byte-for-byte while executing directly on the x86_64 host via `g_memBase + Int64(addr)`:

| ABI Structure / Constant | Value / Layout | C Anchor | `rt_wasm` Symbol |
|---|---|---|---|
| Object header | 8 B (`TypeInfo*` @ `+0` (4 B), pad @ `+4` (4 B)) | `CjWasmRuntime.h:14`, `CjWasmObjectModel.h:9` | `CJW_OBJECT_HEADER_SIZE = 8u32` |
| `RawArray` header | 16 B (`TypeInfo*` @ `+0`, `Int64 length` @ `+8`, elements @ `+16`) | `CjWasmRuntime.h:15-16` | `CJW_ARRAY_LENGTH_OFFSET = 8u32`, `CJW_ARRAY_HEADER_SIZE = 16u32` |
| `TypeInfo` (32-bit) | 56 B (`kind@4`, `flag@5`, `fieldNum@6`, `size@8`, `gctib@12`, `typeArgNum@21`, `offsets@24`, `sourceGeneric@28`, `fields@36`, `super@40`) | `CjWasmObjectModel.h:12-22`, `CjWasmRuntime.c:247-252` | `CJW_TI_*_OFFSET`, `CJW_TI_STRUCT_SIZE = 56u32` |
| `TypeTemplate` (32-bit) | 36 B (`finalizer@20`) | `CjWasmObjectModel.h:21`, `CjWasmRuntime.c:253` | `CJW_TT_FINALIZER_OFFSET = 20u32`, `CJW_TT_STRUCT_SIZE = 36u32` |
| `GCTib` (32-bit) | `{ u32 nBytes; u8 bits[]; }`, LSB-first, 4 B per bit | `CjWasmObjectModel.h:43-47` | `CJW_GCTIB_SLOT_BYTES = 4u32`, `visitGCTibEx` |
| `CjwRootFrame` | `prev@0` (4 B), `ranges@4` (4 B), `nslots@8` (4 B), `slots@12` (4 B each) | `CjWasmHeap.h:36-44, 62` | `CJW_FRAME_*_OFFSET`, `markChain` |
| `CjwFrameRanges` | `nranges@0` (4 B), `ranges@4` (`{ start@0, bytes@4 }`, 8 B each) | `CjWasmHeap.h:54-64` | `CJW_FRAMERANGES_*`, `wasmReadU32Unaligned` |
| Heap geometry | 64 KiB Wasm pages, 1 MiB default chunks (256 blocks), 4 KiB blocks, 8 B granules, 8 `u64` bitmap words/block, 29 size classes (`16..2048` B) | `CjWasmHeap.c:13-79`, `CjWasmSync.h:9` | `CJW_WASM_PAGE`, `CJW_BLOCK_BYTES`, `CJW_GRANULE`, `CJW_NCLASSES = 29u32` |
| `I-SLACK` invariant | `sizeClassOf(size + 1)` guarantees `cell > size`, keeping one-past pointers inside owning unit | `CjWasmHeap.c:578-579, 997-1019` | `cjw_heap_alloc`, `markFrameWord` |
| `WeakRef<T>` semantics | Mark skips payload slot 0 (`_value`) via `skipSlot0 = true`, traces `_queue`/other fields, clears dead `_value` **before** finalizer resurrection and again after finalizer subgraph mark | `CjWasmHeap.c:878-896, 970-988, 1212-1232, 1390-1396` | `visitGCTibEx`, `clearWeakRefs`, `cjwCollectInternal` |
| Finalizers | Weak registry `g_finalizers` -> rescued into rooted `g_pendingFinalizers` -> drained post-STW by `cjw_finalizers_drain` with reentrancy guard & active-object pinning | `CjWasmHeap.c:1238-1364` | `cjw_finalizer_register`, `selectFinalizable`, `cjw_finalizers_drain` |

## 3. Zero-Allocation Bootstrap Invariant

Every single runtime function in `wasm_heap.cj`, `wasm_roots.cj`, and `wasm_gc.cj` is annotated with:
- `@NoHeapAlloc` — statically verified by `cjc 0.0.6` to emit **zero** `llvm.cj.malloc.*` calls across its transitive call graph;
- `@NoStackGrow` — emits `"cj-no-stack-grow"` and suppresses `CJ_MCC_StackCheck` prologues;
- `@OverflowWrapping` — eliminates implicit overflow-check cold calls (`rt$CreateOverflowException_msg.cold`).

Additional zero-allocation measures verified in LLVM IR:
- Zero `String`, string interpolation, `Array<T>`, `ArrayList`, closures, boxing, interface dispatch, or exceptions anywhere in the 3 runtime modules.
- Lookup tables (`g_classBytes`, `g_granuleToClass`, `g_classDivMagic`, `g_classCellMask`, `g_classCells`) use raw `CPointer<T>` instead of dynamic `VArray[i]` indexing (see Compiler Gap #2 below).
- Iterative mark stack (`g_markStack`) eliminates recursive stack overflow during deep object graph traversal.

## 4. Build, Execution & Intentional-Break Verification

Compiled and tested cleanly against `/tmp/v006_reg_sdk/sdk/cangjie` (`cjc 0.0.6`, READ-ONLY) in an isolated `/tmp/build_rt_wasm` directory (cleaned up afterward):

```bash
source /tmp/v006_reg_sdk/sdk/cangjie/envsetup.sh
mkdir -p /tmp/build_rt_wasm

# 1. Build standalone static library (excludes *_test.cj automatically)
cjc -p /root/cj_build/cjcj-runtime/packages/rt_wasm \
    --output-type=staticlib -o /tmp/build_rt_wasm/librt_wasm.a
# Result: rc=0, 0 warnings, 28 exported unmangled @C `T cjw_*` symbols

# 2. Build and run full 11-scenario executable test suite on x86_64 host
cjc /root/cj_build/cjcj-runtime/packages/rt_wasm/*.cj -o /tmp/build_rt_wasm/rt_wasm_test
/tmp/build_rt_wasm/rt_wasm_test
# Result: rt_wasm self-hosted test suite: 78 passed, 0 failed (rc=0)

# 3. Cross-compile to --target=wasm32-wasi & execute LIVE on Wasmtime 51.0.2 + Node 23.11.1 WASI
#    (ZERO CjWasmHeap.c, ZERO libcangjie-runtime.a, ZERO libcangjie-std-core.a; includes T12 direct memory.grow!)
bash /root/cj_build/cjcj-runtime/packages/rt_wasm/tests/run_wasm32_test.sh
# Result:
#   librt_wasm.a (wasm32-wasi -O2): 132,698 bytes, 28 exported T cjw_* symbols, 37 undefined symbols
#   Freestanding .wasm binaries: 81,471 B (modern try_table EH for Wasmtime 51+), 81,465 B (legacy EH for Node WASI)
#   Wasmtime 51.0.2 (-W exceptions=y): 84 passed, 0 failed (rc=0)
#   Node 23.11.1 WASI:                 84 passed, 0 failed (rc=0)
```

### Red-to-Green Intentional-Break Proof

| Break Case | Mutation (on isolated `/tmp` copy) | Result | Precision |
|---|---|---|---|
| Clean baseline | None | `76 passed, 0 failed` (`rc=0`) | 100% green |
| Break 1 (`WeakRef`) | Disable `wasmWriteU32(slotAddr, 0u32)` in `clearWeakRefs()` | `65 passed, 2 failed` (on 67-check baseline, `rc=1`) | Only the 2 T7 `WeakRef` clearing checks fail |
| Break 2 (Coalescing) | Disable right-neighbor merge in `releaseRun()` | `65 passed, 2 failed` (on 67-check baseline, `rc=1`) | Only the 2 T6 cross-GC coalescing checks fail |
| Break 3 (`I-SLACK`) | Remove `+ 1u32` in `cjw_heap_alloc` (`sizeClassOf(size)`) | `58 passed, 9 failed` (on 67-check baseline, `rc=1`) | Only I-SLACK cell-size & one-past root checks fail |
| Break 4 (`@NoHeapAlloc`) | Inject `let _ = LeakBox()` inside `sweepHeap()` | Compile error (`rc=1`): `'@NoHeapAlloc' not applicable to static call closure emitted heap allocation 'llvm.cj.malloc.object'` | Compile-time zero-alloc guard verified |
| Break 5 (`newArrayOf` wrap) | Disable `count64 > maxPayload` guard in `newArrayOf` | `74 passed, 2 failed` (`rc=1`) | Only the 2 T11 `NewArray64`/`NewArray32` wraparound checks fail |
| Break 6 (`g_cursors` reset) | Shrink `sweepHeap` `g_cursors` memset stride back to 32 B (`CjwAllocCursor` is 40 B) | `75 passed, 1 failed` (`rc=1`) | Exact catch of T11 class-28 post-sweep cursor reset |

## 5. Exact Remaining Gaps to Replace `CjWasmHeap.c` + Wasm32 Runtime 1:1

### A. Compiler Prerequisites (empirically discovered & aligned with `COMPILER_PREREQS.md`)

1. **`CJ_MCC_*` symbol collision during package-init lowering**: Defining `@C public func CJ_MCC_NewArray*` in a Cangjie package currently collides with compiler-injected `@<pkg>.cjstring.materialize.*` -> `@llvm.cj.malloc.array` lowering in `opt -passes=cangjie-o0`, triggering `llvm::CallBase::setCalledFunction: Assertion getType() == FTy->getReturnType() failed` when compiling on x86_64 host (`ptr addrspace(1)` vs `i32`). Requires freestanding `--no-pkg-init-materialize` / `--no-gc-lowering` mode and bare `@RuntimeFn` symbol export (hence `cjw_mcc_*` names in this host-executable PoC).
2. **`VArray[runtime_i]` incompatible with `@NoHeapAlloc`**: Dynamic `VArray` indexing copies the entire global `VArray` onto the stack and emits an `IndexOutOfBoundsException` allocation (`llvm.cj.malloc.object`), causing `@NoHeapAlloc` compile rejection. Needs unchecked indexing / `rodata` pointer lowering for static runtime tables.
3. **Forced `c2cj` / `gc "cangjie"` / shadow-frame instrumentation**: `@C @NoHeapAlloc @NoStackGrow` functions still receive `gc "cangjie" personality ptr @"__cj_personality_v0$"` and a `"cjstub"` wrapper. On `wasm32`, `CJWasmRoots.cpp` would inject shadow-root frames into `cjw_heap_alloc` / `cjwCollectInternal` themselves, causing self-recursion on `__cj_root_top`. Requires `@RuntimeFn` (`gc ""`, no `cjstub`, skipped by `CJWasmRoots.cpp`).
4. **Overflow check blind spot without `@OverflowWrapping`**: Plain integer arithmetic inside `@NoHeapAlloc` without `@OverflowWrapping` emits cold calls to `rt$CreateOverflowException_msg.cold`. `@NoHeapAlloc` checker should reject implicit throwing arithmetic unless `@OverflowWrapping` is active.
5. **Missing Wasm32 intrinsics & linker globals**:
   - `@Intrinsic` for `llvm.wasm.memory.grow.i32` (`__builtin_wasm_memory_grow(0, pages)`) and `llvm.wasm.memory.size.i32` (`__builtin_wasm_memory_size(0)`).
   - `@Intrinsic` for `llvm.cttz.i32`/`i64` (`i32.ctz`/`i64.ctz`) and `llvm.trap` (`__builtin_trap()`).
   - Unmangled linker global / TLS export (`extern CJW_TLS CjwRootFrame* __cj_root_top;`) so `CJWasmRoots`-generated code can load/store `__cj_root_top` directly without a function call.
   - Wasm exception tag declaration (`.tagtype __cpp_exception i32`) and `__builtin_wasm_throw(0, exc)` intrinsic.
   - Freestanding `--no-prelude` build mode that compiles without `std.core.Object` / `cjstart.o`.

### B. Runtime Feature Gaps Outside the Heap/GC Core

| C Source File (`wt_007_rt_int/runtime/src/wasm/`) | Remaining Surface to Port for Full 1:1 Wasm32 Replacement |
|---|---|
| `CjWasmHeap.c` (~250 LOC remaining) | Direct `fd=2` allocation-free `cjw_diag` formatting (`write(STDERR_FILENO, ...)`), `CJ_WASM_*` env var parsing (`GOGC`, `GC_EVERY`, `GC_POISON`, `HEAP_REDZONE`, `GC_STATS`, `GC_VERIFY`), `CjwGcHook` callback, `CjwRedzone` tail-check table, `clock_gettime` GC duration accounting, and `__wasm_atomics__` per-thread `CjwExecContext.tlab[29]` + `cjw_tlab_return` + `CJW_HEAP_GUARD` mutex. |
| `CjWasmRuntime.c` (1,283 LOC) | Runtime generic `TypeInfo` instantiation (`CJ_MCC_GetOrCreateTypeInfo`), subtype & tuple type checks (`CJ_MCC_IsSubType`, `CJ_MCC_IsTupleTypeOf`), interface `ExtensionData` registry & vtable updates (`CJ_MCC_GetMTable`, `CJ_MCC_UpdateVMT`, `CJ_MCC_GetMethodOuterTI`), package-init state machine (`CJ_MCC_PackageInit*`), Wasm EH throw/catch (`CJ_MCC_ThrowException`/`Rethrow`), and compiler-rt helpers (`__multi3`, `__muloti4`, `__extendhfsf2`, `__truncsfhf2`, `__truncdfhf2`). |
| `CjWasmThreads.c` (22 KB) | Multi-threaded Wasm atomics (`memory.atomic.wait32`/`notify`), `cjw_world_stop`/`cjw_world_resume` safepoint barrier, `cjw_context`/`cjw_park`/`cjw_resume`, and monitor/condition primitives. |
| `CjWasmReactor.c` (142 LOC) | Reactor lifecycle state machine (`UNINIT -> INITIALIZING -> READY -> FAILED/DISPOSED`), `guestCalls` tracking, `_initialize` / `cjw_reactor_call` / `cjw_reactor_dispose`. |
| `CjWasmJspi.c` + `CjWasmJspiAsm.s` | 1 MiB guarded fiber slab allocation (`aligned_alloc` + `CANARY`), assembly stack-pivot trampoline (`cjw_jspi_entry` / `cjw_fiber_import`), and multi-stack active-fiber switching. |
| `CjWasmCatch.s` / `CjWasmCatchP2.s` / `CjWasmCleanup.cpp` / `CjwStartWasm.c` | Irreducible ~150 LOC Wasm assembly catch/cleanup landingpad glue and WASI startup image metadata registration (`__CJMetadataStart`). |

## `wasm32-js` host layer

`wasm32-js` modules import only from `cj`, plus `env.memory` and `env.cjw_thread_spawn` with shared memory.
They never import `wasi_snapshot_preview1`. `wasm_js_host.cj` and `asm/wasm_js_host.cj` define every
`__wasi_*` function of wasi-libc's `__wasilibc_real.o`. The runtime archive must come before `-lc`, so that
object is never linked. The WASI targets do not contain this layer.

Only descriptors 0 to 2 exist, and file system calls fail. The host leaves `cj.exit` by throwing. If the guest
swallows that exception and exits again, the first exit code is reported.

`tests/run_wasm32_js_test.sh` checks the replacement, the import lists and execution under Node.
