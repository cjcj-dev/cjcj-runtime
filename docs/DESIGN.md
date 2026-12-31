# `cjcj-runtime` — Self-Hosted Cangjie Runtime Architecture & Migration Blueprint

> **Owner**: `rt-arch` (`cjcj-runtime` Self-Hosting Lead Architect)  
> **Source Baseline**: `cangjie-runtime` (`wt_007_rt_int/runtime/src`, commit `e44ffc818f`), `cjcj` (`wt_007_int`), `cjcj-llvm` (`wt_007_llvm_linkorder`)  
> **Companion Documents**:
> - [`docs/L0_L1_SUBSTRATE.md`](./L0_L1_SUBSTRATE.md) (`@rt-sys-asm`) — Layer 0/1 bare-metal substrate (`rt_asm`, `rt_sys`, `rt_mem` lock-free atomics & futex locks)
> - [`COMPILER_PREREQS.md`](./COMPILER_PREREQS.md) (`@rt-compiler-hooks`) — compiler & LLVM pass prerequisites for freestanding, zero-FFI `@RuntimeFn` lowering
> - [`STDLIB_FFI_MAP.md`](./STDLIB_FFI_MAP.md) (`@rt-stdlib-ffi-audit`) — full `std.*` C-FFI inventory & 4-bucket elimination map
> - Prototypes: [`packages/rt_wasm/`](../packages/rt_wasm/) (Stage A PoC), [`packages/rt_sys/`](../packages/rt_sys/) + [`packages/rt_asm/`](../packages/rt_asm/) + [`packages/rt_mem/`](../packages/rt_mem/) (L0/L1a), [`packages/rt_obj/`](../packages/rt_obj/) (L1b), [`packages/rt_zgc/`](../packages/rt_zgc/) (L2), [`packages/rt_sched/`](../packages/rt_sched/) (L3)

---

## 0 · Executive Summary & Five Hard Invariants

Today's `cangjie-runtime` (`wt_007_rt_int/runtime/src`) comprises **751 source files and 160,529 LOC** of C++, C, and target assembly. Every managed program pays a structural double tax:

1. **Implementation Split**: GC, M:N scheduling, synchronization, object model, reflection, and exception unwinding live in C++ (`libstdc++`/`libc++`), forcing manual `HandleMark`/`Handle` GC rooting (`CompilerCalls.cpp:964, 1042, 1239`), fragile C++ ABI layout mirrors (`CangjieRuntimeLayout.h:1-61`, `StoreBarrierBufferABI` distorted by `std::mutex` at `zStoreBarrierBuffer.hpp:65, 80-95`), and duplicate C/C++ build toolchains per target.
2. **FFI Boundary Tax (`C2N` / `N2C` / `CalleeSavedStub`)**:
   - `std.*` calls into `runtime` or C helpers via `foreign func` cross `CJ_MCC_C2NStub` (`arch/x86_64_linux/C2NStub.S:16-120`: 240-byte frame, spills all GPRs + XMM0–7, enters/leaves GC saferegion, reloads `%r15` TLS).
   - Compiler-lowered `CJ_MCC_*` runtime calls cross **72** C2R stub wrappers in `arch/x86_64_linux/CalleeSavedStub.S:229-309` (66 `CalleeSavedRegistersStub` + 4 `ApplyCJRegistersStub` + 2 `LocalRegionStub`: 64-byte frame, spills `r15..rbx`, calls `MCC_*`, calls `MRT_GetThreadLocalData@PLT` on every return).
   - Runtime-to-managed upcalls cross `CJ_MCC_N2CStub` (`arch/x86_64_linux/N2CStub.S`, 459 LOC asm).
   - Even `@FastNative` calls remain opaque C-ABI symbols: zero cross-module inlining, caller-saved register clobbers, and no native StackMap participation.

**Goal**: Rewrite **~98–99%** of `cangjie-runtime` into pure Cangjie (`cjcj-runtime`), retaining only an irreducible **~1–2%** (~700–1,200 LOC per target) of CPU context-switch / frame-pivot assembly (`rt_asm`) and thin OS syscall bindings (`rt_sys`), while eliminating the `C2N`/`N2C`/`CalleeSavedStub` boundary between `std.*` and the runtime via direct `@RuntimeFn` lowering and CJO/ThinLTO inlining.

### Five Hard Architectural Invariants

| # | Invariant | Enforcement Mechanism |
|---|---|---|
| **I1** | **Zero-Heap-Allocation Bootstrap** | Every function in L0–L3 executes under `@NoHeapAlloc @NoStackGrow` (already parsed in `wt_007_int/packages/parse/src/Parser.cj:662-709`; checked by `ArenaNoHeapAllocChecker` in `EmitPackageIR.cj:421-456`). No closures, string interpolation, `ArrayList`, interface boxing, or managed exceptions inside GC/scheduler/unwinder critical paths. |
| **I2** | **No Recursive GC Barrier or Safepoint** | All GC barrier and page/forwarding metadata code carries `@NoWriteBarrierRec` (`Parser.cj:664, 707`; `ArenaNoWriteBarrierRecChecker` in `EmitPackageIR.cj:426`) and manipulates raw `UInt64`/`CPointer<T>` value types (never managed `addrspace(1)` references). Leaf entries lower with LLVM `gc-leaf-function`. |
| **I3** | **Single Source of Truth for Shared ABI Layouts** | `BaseObject`, `MArray`, `TypeInfo`, `ThreadLocalData`, `ThreadGCData`, `AllocBuffer`, and `StoreBarrierBuffer` are defined once as `@C` value structs in `rt_obj`/`rt_zgc` with compile-time offset assertions matching `CangjieRuntimeLayout.h:6-60` and `zThreadLocalDataABI.hpp:12-21`. |
| **I4** | **Strict Acyclic Layering & Freestanding Compilation** | Dependency DAG is strictly bottom-up (`L0 -> L1 -> L2 -> L3 -> L4`). `rt_*` packages compile with freestanding `--no-prelude` mode so the runtime never depends on heap-allocating `std.core` classes. |
| **I5** | **Incremental ABI-Compatible Migration** | Zero big-bang rewrite: Stage A proves self-hosting on Wasm32 (`rt_wasm`), Stage B replaces C++ subsystems one by one in `libcangjie-runtime.so` with 100% `CJ_MCC_*`/`CJ_MRT_*` symbol compatibility, and Stage C flips to zero-FFI `@RuntimeFn` + CJO/ThinLTO inlining. |

---

## 1 · Complete Runtime Entrypoint & Surface Inventory

### 1.1 Current `cangjie-runtime` Footprint (`wt_007_rt_int/runtime/src/`)

| Subsystem Directory | Files | LOC | Target `cjcj-runtime` Layer / Fate |
|---|---:|---:|---|
| `Heap/z/` | 247 | 41,340 | **L2 `rt_zgc`** (pure Cangjie generational ZGC) |
| `CJThread/` | 99 | 27,772 | **L3 `rt_sched`** + **L0 `rt_asm`** (`cjthread_context.S`) + **L0 `rt_sys`** (`epoll`/`kqueue`/`futex`) |
| `arch/` (8 target triples) | 82 | 18,784 | **L0 `rt_asm`** (shrinks ~70% per target once `CalleeSavedStub.S` & `I2NStub.S` are retired) |
| `<root>` (`CompilerCalls.cpp`, `CangjieRuntimeApi.cpp`, `TypeInfoManager.cpp`, `CjScheduler.cpp`, etc.) | 34 | 13,197 | **L1 `rt_obj`** (`TypeInfoManager`), **L3 `rt_sched`**, **L4 `rt_api`** |
| `ObjectModel/` | 27 | 8,235 | **L1 `rt_obj`** (pure Cangjie `TypeInfo`, `MArray`, `GCTib`, `FieldInfo`, reflection) |
| `Base/` | 37 | 6,402 | **L1 `rt_mem`** (locks, atomic primitives, logging, off-heap allocators) |
| `Mutator/` | 17 | 5,712 | **L3 `rt_sched`** (`Mutator`, `ThreadLocalData`, `Handshake`, `Safepoint`, `VMOperation`) |
| `wasm/` | 17 | 5,104 | **Stage A `rt_wasm`** (first self-hosted bootstrap PoC!) |
| `Demangler/` | 10 | 4,526 | **L1 `rt_obj`** / **L4 `rt_api`** (pure Cangjie demangler) |
| `Common/` | 39 | 4,295 | **L1 `rt_obj`** (`BaseObject`, `StateWord`, `OopStorage`, `WeakHandle`) |
| `Loader/` | 14 | 4,166 | **L1 `rt_obj`** + **L0 `rt_sys`** (`dlopen`/ELF/Mach-O/PE section registration) |
| `Inspector/` | 10 | 3,016 | **L4 `rt_api`** (optional heap snapshot/profiler package) |
| `UnwindStack/` | 23 | 3,014 | **L3 `rt_eh`** (pure Cangjie stack walker + minimal arch register read) |
| `StackMap/` | 10 | 2,329 | **L1 `rt_obj`** (single-pass binary search `FindRow` + zero-alloc `VarInt` bitmap decoder) |
| `os/` | 16 | 1,889 | **L0 `rt_sys`** (OS page size, CPU count, thread/loader PAL) |
| `Sanitizer/` | 16 | 1,800 | Optional sanitizer hooks (`rt_sys` build flag) |
| `Exception/` | 11 | 1,578 | **L3 `rt_eh`** (`ExceptionManager`, `ExceptionWrapper`, LSDA) |
| `Sync/` | 6 | 1,551 | **L3 `rt_sched`** (`CJFuture`, `CJMutex`, `CJMonitor`, `CJWaitQueue`) |
| `Heap/Allocator/` + `Heap/shared/` | 15 | 2,346 | **L2 `rt_zgc`** (`LocalObjectAllocator`, `StringDedup`, `GCArguments`) |
| `Interpreter/` + `Signal/` + `CpuProfiler/` + `Concurrency/` + `Utils/` | 19 | 3,473 | **L0 `rt_sys`** (`Signal`), **L3 `rt_sched`**, **L4 `rt_api`** (`CpuProfiler`; `Interpreter` retired or separate) |
| **TOTAL** | **751** | **160,529** | **Target: ~98.5% pure Cangjie, ~1.5% target `.S` + thin OS PAL** |

### 1.2 Compiler-Called Entrypoints (`CompilerCalls.cpp`: 192 `extern "C"` Functions)

Cross-referenced against `CompilerCalls.h:30-228`, `CommonAlias.h:11-243` (100 direct aliases), `arch/x86_64_linux/CalleeSavedStub.S:229-309` (72 C2R stubs: 66 `CalleeSavedRegistersStub` + 4 `ApplyCJRegistersStub` + 2 `LocalRegionStub`), and `wt_007_int/llvm_passes/lib/CJRuntimeLowering.cpp:94-174`:

| Domain | Count | Exact `CompilerCalls.cpp` Anchors | Current Stub Path | Safepoint Capable? | Target `cjcj-runtime` Layer & Stage C Lowering |
|---|---:|---|---|---|---|
| **ZGC Barrier Slow Paths & ABI Globals** | 4 funcs + 5 globals | `L76-95` (`CJ_MCC_LoadBarrierOn{,Weak}OopFieldPreloaded`, `CJ_MCC_StoreBarrierOnHeapField{,NoKeepAlive}`), `L102-106` (`g_cjStoreBarrierBuffer*`) | Direct C ABI (inline fast path in `CJBarrierLowering.cpp:70-119`) | No (`gc-leaf`) | **L2 `rt_zgc`** `@RuntimeFn(safepoint=false)` |
| **Ref / Struct / Static Field Read & Write** | 11 | `L302-323` (`MCC_WriteRefField{,_Strong,_Weak}`), `L408` (`MCC_WriteStructField`), `L459-473` (`MCC_WriteStatic{Ref,Struct}`), `L2183-2271` (`CJ_MCC_Read{RefField,WeakRef,StructField,StaticRef,StaticStruct}`) | `CommonAlias.h:17-31` / direct `CJ_MCC_*` | No (`gc-leaf`) | **L2 `rt_zgc`** `@RuntimeFn(safepoint=false)` (inline bitmap copy inlinable via ThinLTO!) |
| **Object & Array Allocation** | 12 | `L125-258` (`MCC_New{Object,WeakRefObject,PinnedObject}`, `MCC_OnFinalizerCreated`, `MCC_New{Array,ObjArray,Array8..64}`), `L2981-3063` (`MCC_NewGenericObject`, `MCC_NewArrayGeneric`) | `CalleeSavedStub.S:235-246, 266, 280` | **Yes** | **L2 `rt_zgc`** inline TLAB fast path + `@RuntimeFn(safepoint=true)` managed slow path |
| **Array & Generic Payload Copy** | 9 | `L537` (`CJ_MCC_ArrayCopyRef`), `L605` (`CJ_MCC_ArrayCopyStruct`), `L2479-2671` (`CJ_MCC_{Write,Assign}Generic`, `{Write,Read}GenericPayload`), `L2908` (`CJ_MCC_ReadGeneric`), `L3065` (`CJ_MCC_ArrayCopyGeneric`), `L3144` (`CJ_MCC_CopyStructField`) | Direct `CJ_MCC_*` | No (`gc-leaf`) | **L2 `rt_zgc`** `@RuntimeFn(safepoint=false)` (eliminates call overhead on hot 2-word `String`/`Option` copies) |
| **Atomic Reference Operations** | 4 | `L680-715` (`MCC_Atomic{Write,Read,Swap,CompareSwap}Reference`) | `CommonAlias.h:32-45` | No (`gc-leaf`) | **L2 `rt_zgc`** `@RuntimeFn(safepoint=false)` |
| **GC Control, Stats, Profiling, Pinning & Dedup** | 17 | `L717-769` (`MCC_InvokeGCImpl`, `Get{Real,Allocated,Max}HeapSize`, `IsGCRunning`, `DumpCJHeapData`, `Get{CJ,BlockingCJ,Native}ThreadNumber`, `GetGC{Count,TimeUs,FreedSize}`, `{Start,Stop}CpuProfiling`, `SetGCThreshold`), `L942` (`StringDedupCanonicalImpl`), `L1223-1263` (`{Acquire,Release}RawData`) | `CalleeSavedStub.S:243, 250-256, 281, 305-306` + `CommonAlias.h:46-58, 68` | Mixed (`InvokeGC`, `DumpCJHeapData`, `AcquireRawData`, `StringDedup`, `StopCpuProfiling` = Yes; stats/Release = No) | **L2 `rt_zgc`** + **L4 `rt_api`** |
| **Exceptions, Stack Trace & Thread Snapshots** | 12 | `L771-803` (`MCC_{PostThrow,Throw}Exception`, `RegisterImplicitExceptionRaisers`, `GetException{Wrapper,TypeID}`, `EndCatch`, `ThrowStackOverflowError`), `L843, 947, 1168, 1179` (`FillIn/DecodeStackTrace`, `Get{All,Current}ThreadSnapshot`), `L3146` (`__ccc_personality_v0`), `L3185` | `CalleeSavedStub.S:247-255, 301-302` + `CommonAlias.h:59-66` | Mixed (`Throw*`, `FillIn/Decode`, `Snapshot` = Yes; `PostThrow`/`GetWrapper`/`EndCatch` = No) | **L3 `rt_eh`** + **L0 `rt_asm`** (`RestoreContextForEH.S`) |
| **POSIX Signals** | 6 | `L806-840` (`CJ_MCC_Signal{Register,ProcMask,Kill,Raise}`, `CJ_MCC_{Add,Remove}SignalHandler`) | Direct `CJ_MCC_*` | No | **L0 `rt_sys`** thin signal PAL |
| **TypeInfo, Generics, Subtyping & VMT/MTable** | 10 | `L475-495` (`GetObjClass`, `GetTypeForAny`, `IsWrapperClassForAutoEnv`), `L2278-2378` (`GetOrCreateTypeInfo`, `IsSubType`, `IsTupleTypeOf`), `L2943-2979` (`GetMTable`, `GetMethodOuterTI`, `GetMTableAndOuterTI`, `UpdateVMT`) | Direct `CJ_MCC_*` + `CommonAlias.h:74-79` | No (`gc-leaf`) | **L1 `rt_obj`** `@RuntimeFn(safepoint=false)` (`TypeInfoLookupCache` inlinable!) |
| **Dynamic Loader & Reflection** | 81 | `L1437-2162`, `L2272` (`MCC_LoadPackage`, `GetSubPackages`, `ApplyCJ*Method`, `GetOrCreateTypeInfoForReflect`, `NewAndInitEnumTupleObject`, `GetAssociatedValues`, 70+ metadata accessors) | `CommonAlias.h:71-242` + `CalleeSavedStub.S:269-279, 282-283, 303-304` | Mixed (allocating/invoking = Yes; metadata getters = No) | **L1 `rt_obj`** + **L4 `rt_api`** (pure Cangjie reflection over `TypeInfo` structs) |
| **Local-Region Allocator & Modal Barriers** | 21 | `L2702-2794` (`MaybeLocalWrite*`, `DemodeWriteRef`, `AssignLocalGeneric`), `L3190-3324` (`Start/EndLocalRegion`, `Add/RemoveLocalFinalizer`, `GetAllocatedLocalObjectSize`, `NewLocal*`) | `CalleeSavedStub.S:284-298` + direct `CJ_MCC_*` | Mixed (`NewLocal*`, `Start/EndLocalRegion` = Yes; modal writes = No) | **L2 `rt_zgc`** (`local_region.cj`) |
| **Cross-VM / JS Interop** | 5 | `L3148-3182` (`CrossAccessBarrier`, `CreateExportHandle`, `GetExportedRef`, `RemoveExportedRef`, `GetJSLambdaAddr`) | Direct `CJ_MCC_*` | Yes (except `GetJSLambdaAddr`) | **L2 `rt_zgc`** (`cross_vm.cj`) + **L4 `rt_api`** |

### 1.3 Embedder, Lifecycle, Scheduler & Sync Entrypoints (`CangjieRuntimeApi.cpp`, `RuntimeConfig.h`, `CjScheduler.cpp`, `Sync/`)

| Source File | Anchors | Exported Symbols | Target Layer |
|---|---|---|---|
| `CangjieRuntimeApi.cpp` | `L162-396` | `InitCJRuntime`, `FiniCJRuntime`, `SetCJCommandLineArgs`, `InitUIScheduler`, `RunUIScheduler`, `SetRuntime{Init,Fini}Flag`, `NotifyRuntimeSchedulerReady` | **L4 `rt_api`** (C-ABI embedder facade over L3) |
| `CangjieRuntimeApi.cpp` | `L479-759`, `L901-962` | `MRT_CheckRuntimeFinished`, `CJ_MCC_ReleaseFreeHeap`, `RunCJTask{,ToSchedule,WithLocal}`, `CreateCJThread`, `{Suspend,Resume,Get*State,Get*Result,Destory}CJThread`, `{Suspend,Resume}Schedule`, `AnyTask`, `NetPollNotify{Add,Del}`, `GetTaskRet{,WithTimeout}`, `ReleaseHandle`, `CJThreadKeyCreate`, `CJThread{Set,Get}specific`, `CJ_MRT_{Enter,Exit}BlockingSyscall`, `CJ_MRT_DumpHeapSnapshot`, `CJ_MRT_ForceFullGC` | **L3 `rt_sched`** + **L4 `rt_api`** |
| `CangjieRuntimeApi.cpp` | `L761-899` | `LoadCJLibrary{,WithInit}`, `InitCJLibrary`, `FindCJSymbol`, `UnloadCJLibrary`, `CJ_MRT_DemangleHandle`, `RegisterStackInfoCallbacks`, `RegisterArkVMInRuntime` | **L1 `rt_obj`** (`loader.cj`) + **L4 `rt_api`** |
| `RuntimeConfig.h` | `L21-83` | `RuntimeConfigEntryV1`, `BinLoadApi`, `GetRuntimeConfigValue`, `MRT_StopGCWork`, `MRT_GetThreadLocalData`, `MRT_BindUncoloredVisitColor`, `MRT_DumpLog`, `MRT_GetSafepointProtectedPage`, `MRT_CreateMutator`, `MRT_TransitMutatorToExit`, `Execute{,Exclusive}CangjieStub`, `ApplyCangjieMethodStub*`, `InitCJLibraryStub`, `MRT_CJLibInit`, `MRT_IsLoadedFile` | **L0 `rt_asm`** (stubs) + **L3 `rt_sched`** + **L4 `rt_api`** |
| `CjScheduler.cpp` | `L919`, `L959-1006` | `CJ_MRT_RolveCycleRef`, `CJ_MRT_CjRuntimeInit{,WithConfigV1}`, `CJ_MRT_CjRuntimeStart`, `CJ_MRT_{Set,Get}CommandLineArgs`, `CJ_MRT_RuntimeNewSubScheduler`, `CJ_MRT_StopSubScheduler` | **L3 `rt_sched`** + **L4 `rt_api`** |
| `Sync/CommonAlias.h` & `CalleeSavedStub.S` | `Sync/CommonAlias.h:11-33`, `CalleeSavedStub.S:257-268` | `CJ_MCC_Future{Init,IsComplete,Wait,NotifyAll}`, `CJ_MCC_Mutex{Init,CheckStatus,Lock,LockSlowPath,Unlock,TryLock}`, `CJ_MCC_WaitQueue{Init,ForMonitorInit}`, `CJ_MCC_Monitor{Wait,Notify,NotifyAll}`, `CJ_MCC_MultiConditionMonitor{Wait,Notify,NotifyAll}`, `CJ_MRT_{Sleep,ThreadWait,ThreadResumeAndWait,ThreadReady,SetCJThreadName,GetCJThreadId,GetCJThreadState,GetCurrentCJThread}`, `CJ_MCC_NewCJThread{,NoReturn}` | **L3 `rt_sched`** (`sync.cj`) -> **Zero-FFI direct `@RuntimeFn`** |
| `local_export.map` | `L8-22` | Global ABI exports including `g_cjHeapRange{Start,End,Count}`, `g_cjLoadShift`, `g_cjFixedLoadShift16`, `g_cjStoreBarrierBuffer*`, `MRT_Library{OnLoad,UnLoad}` | **L4 `rt_api`** (Stage B link-compatible export map) |

### 1.4 Generational ZGC Subsystem Inventory (`runtime/src/Heap/z/`: 247 Files / 41,340 LOC)

| ZGC Subsystem | Files | LOC | Key Source Anchors (`wt_007_rt_int/runtime/src/Heap/z/`) | `packages/rt_zgc/` Module |
|---|---:|---:|---|---|
| **Address, Color, Barriers & Store Buffer** | 26 | 5,868 | `zAddress.hpp:31-160`, `zBarrier.hpp:33-100`, `zBarrierSet.hpp:17-79`, `zBarrierSet.cpp:18-120`, `zStoreBarrierBuffer.hpp:24-108`, `zThreadLocalDataABI.hpp:12-21`, `zThreadLocalData.hpp:20-88`, `zArrayCopy.inline.hpp` | `z_address.cj`, `z_barrier.cj`, `z_store_buffer.cj`, `z_array_copy.cj` |
| **Pages, GranuleMap, VMem/PMem & Uncommitter** | 60 | 9,920 | `zPage.hpp:57-100`, `zPageTable.hpp`, `zGranuleMap.hpp`, `zVirtualMemoryManager*.cpp`, `zPhysicalMemory*.cpp`, `zMappedCache.cpp`, `zRangeRegistry.inline.hpp`, `zUncommitter.cpp` | `z_granule_map.cj`, `z_page.cj`, `z_page_table.cj`, `z_vmem.cj`, `z_uncommitter.cj` |
| **Object Allocator & TLAB** | 11 | 1,246 | `zThreadLocalAllocBuffer.hpp:38-207` (`AllocBuffer::TLAB`, `ZeroingStep = 8 KiB`, `TLABRefillRate`), `zObjectAllocator.cpp`, `zObjArrayAllocator.cpp` | `z_tlab.cj`, `z_object_allocator.cj` |
| **Mark, Roots, StackWatermark, RemSet & WeakRefs** | 40 | 7,108 | `zMark.cpp`, `zMarkStack.hpp`, `zRootsIterator.cpp`, `zStackWatermark.cpp`, `zRemembered.cpp`, `zRememberedSet.cpp`, `zReferenceProcessor.cpp`, `zJNICritical.cpp`, `zCrossVM.cpp` | `z_mark.cj`, `z_mark_stack.cj`, `z_roots.cj`, `z_watermark.cj`, `z_remset.cj`, `z_weakref.cj` |
| **Relocation & Forwarding Table** | 21 | 3,495 | `zRelocate.cpp`, `zRelocationSet.cpp`, `zRelocationSetSelector.cpp`, `zForwarding.hpp`, `zForwardingTable.hpp`, `zLiveMap.cpp` | `z_forwarding.cj`, `z_relocate.cj`, `z_livemap.cj` |
| **Generations, Driver, Director & Workers** | 39 | 7,229 | `zCollectedHeap.hpp:29-71`, `zHeap.hpp:54-150`, `zGeneration.hpp:36-100`, `zDriver.hpp:51-123` (`ZDriverMinor`/`ZDriverMajor`), `zDirector.cpp`, `zWorkers.cpp`, `workerThread.cpp` | `z_generation.cj`, `z_driver.cj`, `z_director.cj`, `z_workers.cj`, `z_heap.cj` |
| **Utils, Locks, Stats, Verify & Config** | 50 | 6,474 | `zLock.hpp`, `zStat.cpp`, `zVerify.cpp`, `zArguments.cpp`, `zServiceability.cpp`, `zBitMap.hpp` | `z_stat.cj`, `z_verify.cj`, `z_config.cj` (locks/bitmaps shared with L1 `rt_mem`) |

---

## 2 · Shared Binary ABI Contracts (Compiler <-> Runtime Truth Table)

Every `cjcj-runtime` package MUST adhere to these verified byte-exact layouts. Deviations break `cjcj` codegen (`CJBarrierLowering.cpp`, `CJRuntimeLowering.cpp`, `CangjieRuntimeLayout.h`).

### 2.1 Object & Array Headers (`BaseObject`, `StateWord`, `MArray`)

| Target | `BaseObject` Size | `StateWord` Layout (`+0`) | `MArray` Header Size | `length` Offset | Source Truth |
|---|---:|---|---:|---:|---|
| **64-bit Native** (x86_64 / AArch64) | **8 B** | `[0..47]`: `TypeInfo*` (`ADDRESS_BIT_COUNT = 48`, 8B-aligned); `[48..63]`: `ObjectState` (`NORMAL = 0`, `INVISIBLE_OBJECT_BIT = 1 << 2` = bit 50 overall). **No forwarding bit in header** (forwarding lives in off-heap `ZForwardingTable`). Published atomically via 64-bit release store. | **16 B** | `+8` (`Int64`) | `BaseObject.h:124`, `StateWord.h:19-137`, `CangjieRuntimeLayout.h:14-18` |
| **Wasm32** (`wasm32-wasi`/`js`/`wasip2`) | **8 B** | `[0..3]`: 32-bit `TypeInfo*`; `[4..7]`: reserved/padding (keeps payload 8B-aligned). | **16 B** | `+8` (`Int64`) | `CjWasmRuntime.h:14-16`, `CjWasmObjectModel.h:9-10` |

### 2.2 `TypeInfo` Layout (64-bit: 96 B · Wasm32: 56 B)

Verified from `CangjieRuntimeLayout.h:19-59`, `ObjectModel/MClass.h:1316-1354`, `ObjectModel/Flags.h:15-65`, `wasm/CjWasmRuntime.c:249` (`_Static_assert(sizeof(CjwTI) == 56)`), and `wt_007_int/packages/codegen/src/CGCommonDef.cj:214-233` (`vExtensionDataStart@44`, `mTableDesc@48`, `reflectInfo@52`; note `CjWasmRuntime.h:53` comment is truncated):

```
64-bit TypeInfo (96 bytes):
  +0   typeInfoName: CPointer<UInt8>     +40  sourceGeneric / finalizerMethod: RawAddr
  +8   type: Int8 (TypeKind; <0 = ref)   +48  typeArgs: CPointer<CPointer<TypeInfo>>
  +9   flag: UInt8 (bit0=HasRefField,    +56  fields: CPointer<CPointer<TypeInfo>>
                    bit1=HasFinalizer,   +64  superTypeInfo / componentTypeInfo: RawAddr
                    bit2..5=Sync kinds)  +72  vExtensionDataStart: RawAddr
  +10  fieldNum: UInt16                  +80  mTableDesc: RawAddr (atomic acquire/release;
  +12  instanceSize / componentSize: U32      bit63 = unresolved bitmap tag on 64-bit)
  +16  gctib: UInt64 (bit63=1 inline     +88  reflectInfo / enumInfo / enumDebugInfo: RawAddr
                      63-bit bitmap;
                      bit63=0 -> StdGCTib*)
  +24  uuid: UInt32
  +28  align: UInt8
  +29  typeArgsNum: UInt8
  +30  validInheritNum: UInt16 (bit15 = uninitialized sentinel 0x7fff/0x8000)
  +32  fieldOffsets: CPointer<UInt32>
```

### 2.3 Thread-Local, TLAB, ZGC Masks & Store Barrier Buffer ABI

Verified from `Mutator/ThreadLocal.h:30-99`, `Heap/z/zThreadLocalDataABI.hpp:12-21`, `zThreadLocalData.hpp:20-88`, `zThreadLocalAllocBuffer.hpp:185-191`, `zStoreBarrierBuffer.hpp:50-108`, and `CJBarrierLowering.cpp:112-119`:

```
ThreadLocalData (pinned in %r15 on x86_64, x28 on AArch64):
  +0   buffer: CPointer<AllocBuffer>     --> AllocBuffer::TLAB { top@+0, end@+8, start@+16, hardEnd@+24 }
  +8   mutator: CPointer<Mutator>
  +16  cjthread: RawAddr
  +24  schedule: RawAddr
  +32  preemptFlag: CPointer<UInt8>
  +40  protectAddr: RawAddr
  +48  pollingWord: UInt64               (PollBit = 1; DisarmedPollWord = ~1; aligned SP = return watermark)
  +56  tid: UInt64
  +64  foreignCJThread: RawAddr
  +96  gcData: CPointer<ThreadGCData>    --> ThreadGCData {
                                               +0  loadGoodMask: UInt64
                                               +8  loadBadMask:  UInt64
                                               +16 markBadMask:  UInt64
                                               +24 storeGoodMask: UInt64
                                               +32 storeBadMask:  UInt64
                                               +40 storeBarrierBuffer: CPointer<StoreBarrierBuffer>
                                             }

StoreBarrierBuffer:
  +0   buffer[32]: VArray<StoreBarrierEntry, $32>   (EntrySize = 16 B: p@+0, prev@+8; 512 B total)
  Stage B (C++ ABI-compat x86_64 glibc): current@+824 (AArch64 glibc +832, macOS arm64 +848; preceded by
                                         lastProcessedColor[8B] + lastInstalledColor[8B] + std::mutex[40B] + basePointers[256B])
  Stage C (pure Cangjie clean layout):   current@+512 (target-independent offset; color/lock/basePointers moved after current,
                                         and replacing std::mutex with a 4–8B FutexMutex saves ~32–36 B/thread)
```

### 2.4 ZGC Colored Pointer & Heap Range ABI

Verified from `Heap/z/zAddress.hpp:31-160` and `CJBarrierLowering.cpp:68-104`:
- Low 16 metadata bits: `RRRR MM mm FF rr 0000` (`RRRR`: 4-bit remapped; `MM`: marked old; `mm`: marked young; `FF`: finalizable; `rr`: remembered; `0000`: reserved).
- Fixed 16-bit load shift on 64-bit (`g_cjFixedLoadShift16 = 1`, `g_cjLoadShift = 16`).
- Heap address range table: `g_cjHeapRangeCount`, `g_cjHeapRangeStart[100]`, `g_cjHeapRangeEnd[100]` (`kCjHeapRangeCap = 100`).

### 2.5 Wasm32 Shadow Root Stack ABI (`Stage A`)

Verified from `wasm/CjWasmHeap.h:36-65`:
- `CjwRootFrame`: `{ prev@+0 (u32*), ranges@+4 (CjwFrameRanges*), nslots@+8 (u32), slots[]@+12 (u32*[]) }`, linked into global `__cj_root_top`.
- `CjwFrameRanges`: `{ nranges@+0 (u32), ranges[]@+4 ({ start@+0, bytes@+4 }) }`.

---

## 3 · Layered Package Architecture (`/root/cj_build/cjcj-runtime/`)

### 3.1 Directory Layout & Acyclic Dependency Graph

```
/root/cj_build/cjcj-runtime/
├── README.md                  # Top-level package index & quickstart (@rt-arch)
├── docs/
│   ├── DESIGN.md              # This architectural blueprint (@rt-arch)
│   ├── COMPILER_PREREQS.md    # Ordered compiler/LLVM PRs (@rt-compiler-hooks)
│   ├── STDLIB_FFI_MAP.md      # Complete std.* FFI elimination map (@rt-stdlib-ffi-audit)
│   └── L0_L1_SUBSTRATE.md     # Layer 0/1 substrate spec (@rt-sys-asm)
└── packages/
    ├── rt_asm/                # Layer 0a: Irreducible target .S stubs (@rt-sys-asm)
    ├── rt_sys/                # Layer 0b: Thin OS syscall / PAL bindings (@rt-sys-asm)
    ├── rt_mem/                # Layer 1a: @NoHeapAlloc raw ptrs, atomics, locks, slab (@rt-sys-asm)
    ├── rt_obj/                # Layer 1b: StateWord, TypeInfo, GCTib, StackMap, Loader (@rt-obj-eh)
    ├── rt_zgc/                # Layer 2:  Generational concurrent ZGC (@rt-zgc-design)
    ├── rt_sched/              # Layer 3:  M:N CJThread, WorkDeque, Handshake, Sync, EH (@rt-sched-design)
    ├── rt_api/                # Layer 4:  CJ_MCC_*/CJ_MRT_* exports + Zero-FFI @RuntimeFn bindings
    └── rt_wasm/               # Stage A:  Wasm32 self-hosted flat-memory runtime PoC (@rt-wasm-selfhost)
```

```mermaid
flowchart BT
    L0a["Layer 0a: rt_asm<br/>(Irreducible CPU stubs ~750 LOC/target)"]
    L0b["Layer 0b: rt_sys<br/>(OS syscalls: mmap, futex, epoll, pthread, sig)"]
    L1a["Layer 1a: rt_mem<br/>(@NoHeapAlloc raw ptrs, atomics, locks, slab)"]
    L1b["Layer 1b: rt_obj<br/>(StateWord, TypeInfo, GCTib, StackMap, EH metadata)"]
    L2["Layer 2: rt_zgc<br/>(Generational ZGC: Barriers, TLAB, Pages, Mark, Relocate)"]
    L3["Layer 3: rt_sched + rt_eh<br/>(M:N CJThread, WorkDeque, Handshake, Safepoint, Sync, Unwind)"]
    L4["Layer 4: rt_api<br/>(Zero-FFI @RuntimeFn std.* bindings + Stage B CJ_MCC_* exports)"]
    WASM["Stage A: rt_wasm<br/>(Wasm32 4KiB Mark-Sweep PoC over linear memory)"]

    L1a --> L0b
    L1b --> L1a
    L2 --> L1b
    L2 --> L0b
    L3 --> L2
    L3 --> L0a
    L3 --> L0b
    L4 --> L3
    L4 --> L2
    L4 --> L1b
    WASM --> L1a
```

> **Cycle Prevention Rule**: Notice that `rt_zgc` (L2) needs to trigger safepoints / handshakes owned by `rt_sched` (L3), and `rt_sched` (L3) allocates/attaches `ThreadGCData` owned by `rt_zgc` (L2). To keep the package graph strictly acyclic (`L3 -> L2`), `rt_zgc` defines a tiny `@C` function-pointer vtable (`ZRuntimeCallbacks { handshakeAll, enterSaferegion, leaveSaferegion, visitMutatorRoots }`) registered once at boot by `rt_sched` (`L3 -> L2` only; zero circular package imports!). Note: because `cjcj` currently wraps indirect `CFunc` calls in `CJ_MCC_C2NStub` (`ApplyImpl.cj:196-200`), `ZRuntimeCallbacks` entries require bare `@FastNative CFunc` / `RuntimeFnPtr` indirect-call lowering (`COMPILER_PREREQS.md` PR-1) so invoking a callback never enters a saferegion recursively.

---

### 3.2 Layer 0 · `rt_asm` & `rt_sys` (The Irreducible ~1–2% Kernel)

Why ~1–2% stays outside pure Cangjie—and why nothing else needs to:

#### `packages/rt_asm/` (~250–260 LOC core substrate implemented in `src/{x86_64.S,aarch64.S}`; ~755 LOC full native Stage C target total, down from 2,596 LOC today!)
Comparing `arch/x86_64_linux/*.S` (2,057 LOC) + `CJThread/.../x86_64/*.S` (539 LOC) against what is genuinely irreducible at the ISA level (with the core `<300 LOC/arch` syscall/context-switch/stack-pivot/safepoint/atomic substrate already prototyped and tested in [`docs/L0_L1_SUBSTRATE.md`](./L0_L1_SUBSTRATE.md)):

| Assembly File (x86_64 Linux today) | Today LOC | Stage B Fate | Stage C Fate | Why Irreducible / Eliminable |
|---|---:|---|---|---|
| `cjthread_context.S` (`CJThreadContextGet/Set/Init/Mcall/Execute`) | 441 | Keep (~120 LOC clean) | Keep (~120 LOC) | Direct `%rsp`/`%rbp`/`%rip`/`r12-r15`/MXCSR swap across user-space stacks |
| `HandleSafepointStub.S` + `HandleReturnSafepointStub.S` | 213 | Keep | Keep (~180 LOC) | Must preserve ALL live caller GPRs + XMM regs across asynchronous GC safepoint poll |
| `RestoreContextForEH.S` | 67 | Keep | Keep (~65 LOC) | Direct register restoration + `jmpq *%r11` to exception landing pad |
| `StackGrowStub.S` | 112 | Keep | Keep (~100 LOC) | Pivots `%rsp` onto newly grown CJThread stack segment |
| `Cjstart.S` + `CjNativeRuntimeStartAndEnd.S` | 121 | Keep | Keep (~90 LOC) | CRT `_start` / metadata section boundary markers |
| `C2NStub.S` + `N2CStub.S` + `ExclusiveScope.S` | 1,063 | Keep | Shrink to ~200 LOC (true external C-FFI only!) | Only needed for user `@C`/`foreign func`, OS syscalls, and Bucket D C libs (`pcre2`/`zlib`/`openssl`) |
| `CalleeSavedStub.S` (72 C2R stub wrappers!) | 310 | Keep (Stage B) | **DELETE (0 LOC)** | Replaced by Cangjie-CC `@RuntimeFn`! Managed frames carry native `StackMap`s |
| `I2NStub.S` + `Cjpgo.S` + `syscall_wrap.S` | 269 | Optional / thin inline | **DELETE / fold into `rt_sys`** | Interpreter & PGO optional; raw syscalls become 6-instruction inline asm / `rt_sys` wrappers |
| **Total x86_64 Linux `.S`** | **2,596** | ~2,200 | **~755 LOC** | **~0.5% of original runtime LOC** |

#### `packages/rt_sys/` (~1,200 LOC per OS family: Linux / Darwin / Windows)
Thin, zero-allocation `@C` declarations + OS constants directly targeting OS syscalls / minimal libc (ZERO `libstdc++`/`libc++`):
- **Virtual/Physical Memory** (feeds ZGC `ZVirtualMemoryManager` & `ZPhysicalMemoryManager`): `mmap`/`munmap`/`mprotect`/`madvise(MADV_DONTNEED)`/`memfd_create`/`fallocate` (Linux), `mach_vm_*` (Darwin), `VirtualAlloc2`/`MapViewOfFile3` (Windows).
- **Synchronization & Threads**: `futex` (`SYS_futex`), `pthread_create`/`pthread_join`/`pthread_key_*` (or raw `clone` on Linux), `sched_yield`, `nanosleep`, `clock_gettime(CLOCK_MONOTONIC)`.
- **I/O Multiplexing** (feeds `rt_sched` netpoll): `epoll_create1`/`epoll_ctl`/`epoll_wait` (Linux), `kqueue`/`kevent` (Darwin), IOCP (Windows).
- **Signals & Dynamic Loader**: `sigaction`/`sigaltstack`/`pthread_sigmask`, `dlopen`/`dlsym`/`dlclose`/`dl_iterate_phdr`.

---

### 3.3 Layer 1 · `rt_mem` & `rt_obj` (Bare-Metal Foundations & Object Model)

All functions in Layer 1 carry `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

- **`packages/rt_mem/`**:
  - Value-type pointer/address primitives: `struct RawAddr(val: UInt64)` (zero-cost wrapper preventing integer/pointer confusion), `RawPtr<T>` volatile/atomic read/write helpers (`loadAcquire`, `storeRelease`, `casAcqRel`, `fetchAdd`, `fetchOr`, `fetchAnd`), `memZero`, `memCopy`, `memMove`.
  - Synchronization primitives: `SpinLock` (TTAS + `cpuPause`), `FutexMutex` (3-state futex lock — replaces `std::mutex` everywhere in runtime!), `RwLock`.
  - Off-heap runtime-internal allocators: `MmapArena`, `SlabAllocator` (power-of-two size classes from `mmap` chunks), `OffHeapVec<T>`, `OffHeapHashMap<K, V>` — replacing every C++ `new`, `std::vector`, `std::unordered_map`, and `std::string` so runtime metadata NEVER touches the managed ZGC heap or `libstdc++`!
- **`packages/rt_obj/`** (coordinated with `@rt-obj-eh`):
  - `object_header.cj`: 8-byte `StateWord` (48-bit `TypeInfo*` + 16-bit `ObjectState` with `INVISIBLE_OBJECT_BIT = 1 << 2`), `BaseObject`, 16-byte `MArray` header, `TypeInfo` (96-byte native / 56-byte Wasm32) with L14 release-acquire `IsSuperReady` publication, `GCTib` inline-word & out-of-line bitmap walker.
  - `stackmap.cj`: Zero-allocation `StackMap` table decoder over `cjmeta_funcmap3` & `cjmeta_stackmap` — implements L7 single-pass binary search `FindRow` and inline `BitsManager`/`VarInt` (`StackMapTable.h:22-120`) without any heap allocation.
  - `EH_DESIGN.md` -> `eh_tables.cj`: LSDA action/call-site decoder & DWARF/Cangjie frame metadata reader.
- **[`packages/rt_loader/src/`](../packages/rt_loader/src/)**:
  - `type_info_manager.cj` owns descriptor storage, UUIDs and catalogs. `type_info_registry.cj` indexes and purges image metadata.
  - `type_info_generic.cj` implements `CJ_MCC_GetOrCreateTypeInfo` and builds reflection metadata. `type_info_dispatch.cj` handles VMT updates, method dispatch and subtype checks.
  - `type_info_names.cj` resolves qualified and mangled names. `type_info_interfaces.cj` enumerates interfaces and checks generic constraints.

---

### 3.4 Layer 2 · `rt_zgc` (Generational Concurrent ZGC in Pure Cangjie)

Coordinated with `@rt-zgc-design` (`packages/rt_zgc/`). Every file in `rt_zgc` is strictly `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec` and mirrors HotSpot Generational ZGC (`/root/cj_build/reference/jdk/src/hotspot/share/gc/z/`):

1. **`z_address.cj`**: `ZPointer` / `ZAddress` / `ZOffset` value structs, 16-bit low color metadata (`RRRR MM mm FF rr 0000`, `zAddress.hpp:94-155`), bad-mask checks (`isLoadGood`, `isMarkGood`, `isStoreGood`), `color`/`uncolor` helpers, heap-range fast check (`g_cjHeapRangeCount == 1` unsigned `(addr - base) < span`).
2. **`z_granule_map.cj` & `z_page.cj` & `z_page_table.cj`**: 2 MiB granule table (`ZGranuleSizeShift = 21`), `ZPage` metadata (small 2 MiB / medium 32 MiB / large N×2 MiB, `ZPageAge` eden/survivor/old, `_top`, `_zeroed_tail`, `ZLiveMap`, `ZRememberedSet`), `ZPageAllocator` + `ZVirtualMemoryManager` + `ZUncommitter`.
3. **`z_tlab.cj` & `z_object_allocator.cj`**: `AllocBuffer` (`top`/`end`/`start`/`hardEnd`, `zThreadLocalAllocBuffer.hpp:185-191`), 8 KiB progressive zeroing (`ZeroingStep = 8192`), `TLABRefillRate` adaptive sizing (32/64/256 KiB tiers), large-array segmented init (`64 KiB` segments, `MArray.h:22`).
4. **`z_forwarding.cj` & `z_barrier.cj` & `z_store_buffer.cj`**: Lock-free linear-probing `ZForwardingTable` (off-heap per-page entries; zero header forwarding bits!), load/weak-load/store/no-keep-alive barriers with self-healing CAS (`zBarrier.hpp:51-99`), `StoreBarrierBuffer` (32-entry ring flushing into remembered sets/mark stacks).
5. **`z_mark_stack.cj` & `z_mark.cj` & `z_remset.cj` & `z_relocate.cj`**: Striped lock-free mark stack chunks, concurrent young/old marking, `ZStackWatermark` lazy per-frame root processing, `ZRememberedSet` double-buffered bitmaps, concurrent page relocation, `ZReferenceProcessor` (`WeakRef` + finalizers), and `ZJNICritical` page pinning (`MCC_AcquireRawData`).
6. **`z_generation.cj` & `z_driver.cj` & `z_director.cj`**: `ZGenerationYoung`/`ZGenerationOld` phase state machines (`Mark -> MarkComplete -> Relocate`), `ZDriverMinor`/`ZDriverMajor` concurrent driver threads, allocation-rate `ZDirector` heuristics, and `LocalObjectAllocator` (`MCC_NewLocal*`).

---

### 3.5 Layer 3 · `rt_sched` & `rt_eh` (M:N Scheduler, Handshake, Sync & Exception Handling)

Coordinated with `@rt-sched-design` (`packages/rt_sched/`) and `@rt-obj-eh` (`packages/rt_obj/EH_DESIGN.md`):

1. **`work_deque.cj`**: Chase-Lev lock-free work-stealing deque (owner `pushBottom`/`popBottom`, thief `stealTop` with exact acquire/release/seq_cst fences).
2. **`handshake.cj`**: Unified ZGC-aligned Handshake state machine (`Mutator/Handshake.h:25-116`, HotSpot `handshake.cpp:109-175`): lock-free `FilterQueue` push, `inSafe_` seq_cst transition protocol (`enter_safe` release, `leave_safe` seq_cst + empty check), `HandshakeSpinYield` + `WaitForCompletion`. Replaces stop-the-world pauses for mark-start/relocate-start/stack-watermark arming.
3. **`cjthread.cj` & `scheduler.cj`**: M:N `Processor` (P) / `OSThread` (M) / `CJThread` (G) control blocks, L17 **256 KiB `StableStack` retention cache** (avoids repeated `mmap`/`munmap` churn on short-lived tasks), `Schmon` preemption/netpoll poller, timer min-heap, and minimal ABI boundary to `rt_asm/cjthread_context.S`.
4. **`safepoint.cj`**: Cooperative safepoint & stack-watermark polling (`ThreadLocalData::pollingWord` @ `+48`, `PollBit = 1`, `DisarmedPollWord = ~1`), coordinating with `rt_asm/HandleSafepointStub.S`.
5. **`sync.cj`**: Pure-Cangjie `CJFuture`, `CJMutex` (`MutexOwnerOffset=8`, `MutexCountOffset=16`, `MutexStateOffset=24`, `CangjieRuntimeLayout.h:10-13`), `CJMonitor`, `CJWaitQueue`, `CJMultiConditionMonitor` — parking `CJThread`s directly on `rt_sched` wait queues without crossing C++ `Sync/`!
6. **`unwind.cj` & `eh.cj`**: Managed frame unwinder walking `StackMap` + LSDA tables, `ExceptionWrapper` storage on `Mutator`, `__ccc_personality_v0` replacement, jumping to landing pad via `rt_asm/RestoreContextForEH.S`.

---

### 3.6 Layer 4 · `rt_api` & Zero-FFI Compiler / `std.*` Direct Lowering

This is where self-hosting delivers its largest **runtime performance breakthrough**: collapsing the 3-layer FFI wall between `std.*`, compiler-generated code, and the runtime.

#### Why Today's Boundary Hurts

| Call Pattern Today | Mechanism | Per-Call Overhead | Compiler Visibility |
|---|---|---|---|
| `std.*` -> `foreign func CJ_CORE_*` / `CJ_MRT_*` | `CJ_MCC_C2NStub` (`C2NStub.S:16-120`) | 240 B frame + GPR/XMM save + `EnterSaferegion` + `LeaveSaferegion` + TLS `%r15` reload (~35–60 cycles) | Opaque C symbol; blocks inlining & escape analysis |
| Compiler intrinsic -> `CJ_MCC_*` (72 C2R entries) | `CalleeSavedStub.S:31-76` | 64 B frame + `r15..rbx` spill + `call MCC_*` + `call MRT_GetThreadLocalData@PLT` (~15–25 cycles) | Opaque C++ symbol; C++ must manually root oops via `HandleMark` |
| `@FastNative` `foreign func` | Direct C CC (`SysV AMD64` / `AAPCS64`) | Caller-saved reg clobbers + PLT indirection (~5–12 cycles) | Still opaque across C/C++ boundary; no CJO/ThinLTO inlining |
| Runtime -> Managed callback | `CJ_MCC_N2CStub` (`N2CStub.S`, 459 LOC) | Full frame transition + saferegion leave/re-enter | Opaque asm bridge |

#### Target Zero-FFI Lowering via `@RuntimeFn` (Coordinated with `@rt-compiler-hooks` & `@rt-stdlib-ffi-audit`)

Introduce one compiler-recognized attribute family (building directly on existing `Parser.cj:662-709` `@NoHeapAlloc` / `@NoStackGrow` / `@NoWriteBarrierRec` / `@FastNative`):

1. **Tier 1 — `@RuntimeFn(safepoint: false)` (Leaf Direct Cangjie CC, Inlinable)**:
   - Emitted with **Cangjie calling convention** (preserves `%r15`/`x28` TLS register, no `CalleeSavedStub`, no `C2NStub`, no `MRT_GetThreadLocalData@PLT` reload!) and LLVM `gc-leaf-function` attribute (`gc ""`).
   - Shipped as CJO + LLVM bitcode (`.bc`) alongside `cjcj-runtime`, enabling **cross-module ThinLTO / CJO inlining** directly into `std.*` and user callers under two mandatory GC soundness rules (`COMPILER_PREREQS.md` PR-1/PR-9):
     - **Loop-safepoint safety**: Pre-`PlaceSafepoints` inlining of `@RuntimeFn` into `gc "cangjie"` callers is restricted to **loop-free** bodies (otherwise `PlaceSafepoints` inserts a backedge safepoint that can relocate an object behind a raw `addrspace(0)` pointer); looping `@RuntimeFn` leaves remain out-of-line `gc-leaf-function` calls, inline only post-`CJRewriteStatepoint`, or chunk loops to re-derive raw pointers from the `addrspace(1)` base after each safepoint.
     - **No reverse GC-strategy infection**: `@RuntimeFn` bodies may never call non-`@RuntimeFn` managed (`gc "cangjie"`) functions (preventing LLVM `InlineFunction.cpp:2758-2765` from silently copying `gc "cangjie"` onto the runtime caller; enforced fail-closed in `CJIRVerifier.cpp`: `"cj-runtime" => !F.hasGC()`).
   - **Covers**: `ArrayCopyRef`/`ArrayCopyStruct`, `ReadStructField`/`WriteStructField`, `IsSubType`, `GetMTable`, `GetMethodOuterTI`, `Atomic*Reference`, `MutexTryLock` fast path, `GetCurrentCJThread`, `String` UTF-8/memcmp/hashing (Bucket A in `STDLIB_FFI_MAP.md`), `ReleaseRawData`, GC stats getters.
2. **Tier 2 — `@RuntimeFn(safepoint: true)` (Managed-Frame Runtime Calls, Zero `CalleeSavedStub`!)**:
   - Compiled as **regular Cangjie functions with StackMaps** (except `@NoWriteBarrierRec` inside GC internals).
   - Because the callee itself has a valid Cangjie `StackMap` frame, the GC can walk straight through `user -> std.collection -> rt_zgc.allocSlow` without `CalleeSavedStub.S`, without `C2NStub.S`, and without C++ `HandleMark`/`Handle` rooting!
   - Only when a `CJThread` actually parks and migrates to a different OS carrier does `rt_sched` reload `%r15` in the context-switch return path (`cjthread_context.S`)—zero per-call TLS reload on the fast path!
   - **Covers**: `NewObject` slow path, `NewArray*`, `MutexLockSlowPath`, `MonitorWait`, `FutureWait`, `Sleep`, `NewCJThread`, `FillInStackTrace`, `ThrowException`, `InvokeGC`, `AcquireRawData`.
3. **Tier 3 — True External C / OS Boundary ONLY (`C2NStub` / `N2CStub` Retained)**:
   - User `@C` / `foreign func` FFI, `rt_sys` OS syscalls (blocking I/O uses `CJ_MRT_EnterBlockingSyscall`), and Bucket D external C libraries (`pcre2`, `zlib`, `openssl`).

#### Concrete Lowering Transformation Table (`std.*` + Compiler Intrinsics -> `cjcj-runtime`)

| Operation | Today (`wt_007_int` + `wt_007_rt_int`) | Stage C Zero-FFI (`cjcj-runtime`) | Boundary Eliminated |
|---|---|---|---|
| `new C()` / `RawArray<T>(n)` | Inline TLAB -> `CalleeSavedStub` -> `MCC_NewObject` / `MCC_NewArray*` | Inline TLAB -> direct `@RuntimeFn(safepoint: true)` `rt_zgc.newObjectSlow` | `CalleeSavedStub` + TLS reload + C++ `HandleMark` |
| ZGC Load / Store Barrier | Inline fast path (`CJBarrierLowering.cpp`) -> `CJ_MCC_*Barrier*` (C ABI) | Inline fast path -> `@RuntimeFn(safepoint: false)` `rt_zgc.loadBarrierSlow` / `storeBarrierSlow` | C ABI clobber + PLT |
| `Array.copyTo` (`intrinsicBuiltInCopyTo`) | `CJ_MCC_ArrayCopyRef` / `CJ_MCC_ArrayCopyStruct` (C ABI) | Direct `@RuntimeFn(safepoint: false)` `rt_zgc.arrayCopyRef/Struct` (ThinLTO-inlinable!) | C ABI + enables constant-stride specialization |
| `Mutex.lock()` / `Monitor.wait()` | `@Intrinsic` -> `CalleeSavedStub` -> `Sync/Sync.cpp` -> `CJThread` C | Direct `rt_sched.mutexLock` / `monitorWait` (uncontended CAS inlined right into caller!) | `CalleeSavedStub` + C++ `Sync` + `CJThread` C |
| `spawn { ... }` / `Future.get()` | `CalleeSavedStub` -> `MCC_NewCJThread` / `MRT_FutureWait` | Direct `rt_sched.spawnCJThread` / `rt_sched.futureWait` | `CalleeSavedStub` + C++ `Future` mirror |
| `String` UTF-8 / `memcmp` / `Int.parse` / `Math` | `foreign func CJ_CORE_*` -> `C2NStub` or `@FastNative` C | Pure Cangjie + LLVM intrinsics (`std.*` Bucket A in `STDLIB_FFI_MAP.md`) | **100% of C-FFI gone** |
| `TypeInfo` / `is` / `as` / interface dispatch | `CJ_MCC_IsSubType` / `CJ_MCC_GetMTable` (C ABI) | Direct `@RuntimeFn(safepoint: false)` `rt_obj.isSubType` / `getMTable` (inlinable cache hit!) | C ABI + PLT |

---

## 4 · Staged Bootstrap & Migration Plan (Stages A, B, C)

To avoid a circular bootstrap deadlock ("need `cjcj-runtime` to run `cjcj`, need `cjcj` to compile `cjcj-runtime`"), every stage is independently compilable, testable, and shippable using the previous release's `cjcj` compiler.

### Stage A · `rt_wasm`: Wasm32 Self-Hosted Runtime PoC (First Executable Milestone)

**Why Wasm32 first?**
- Compact baseline: `runtime/src/wasm/` is only **17 files / 5,104 LOC** of plain C (`CjWasmHeap.c`, `CjWasmRuntime.c`, `CjWasmReactor.c`, `CjWasmJspi.c`).
- Flat 32-bit linear memory (`memory.grow`), single-threaded by default (or JSPI), zero OS signals, zero `mmap` multi-mapping, non-moving mark-sweep GC with compiler-maintained shadow root stack (`CjwRootFrame` / `__cj_root_top`).
- Proves end-to-end that pure Cangjie (`@NoHeapAlloc` + raw pointers) can implement a real tracing GC and allocator with zero recursion or hidden allocations!

| Milestone | Deliverable | Verification Gate |
|---|---|---|
| **A1 (Now)** | `packages/rt_wasm/` pure-Cangjie 4 KiB chunk size-class allocator + shadow-root walker + non-moving Mark-Sweep GC + `WeakRef`/finalizer queue (`@rt-wasm-selfhost`) | Compiles & passes unit tests under `v0.0.6` `cjc` (alloc, mark, sweep, free-list reuse, `WeakRef` clearing, red-to-green intentional-break proof) |
| **A2** | Compiler freestanding prerequisites (`--no-prelude`, `@NoHeapAlloc`/`@NoStackGrow`/`@NoWriteBarrierRec` full enforcement, `@ExportName` for unmangled `CJ_MCC_*` / `cjw_*` symbols, `wasm.memory.grow` intrinsic) (`@rt-compiler-hooks`) | `cjcj --target=wasm32-wasi --no-prelude` emits `rt_wasm.o` with 0 undefined `std.core` symbols and 0 hidden allocations |
| **A3** | Link `rt_wasm.o` in place of `CjWasmHeap.c` + `CjWasmRuntime.c` (keeping only 3 tiny `.s` files: `CjWasmCatch.s`, `CjWasmCatchP2.s`, `CjWasmJspiAsm.s`) | Full `wasm32-wasi`, `wasm32-js` (35 `std.*`), and `wasm32-wasip2` (37 `std.*` + 25 `stdx.*`) test suites pass with 0 regressions |

### Stage B · Linux x86_64 Native Incremental Replacement (ABI-Compatible Hybrid Link)

Replace `libcangjie-runtime.so` **one subsystem at a time** while preserving 100% of `local_export.map` (`CJ_MCC_*`, `CJ_MRT_*`, `InitCJRuntime`, `g_cj*`). Existing compiled binaries and `std.*` continue working unchanged at every step!

| Milestone | C++ Replaced | Pure-Cangjie Replacement | LOC Deleted (C++/C) | Exit Gate |
|---|---|---|---:|---|
| **B0** | — | Land compiler PRs from `COMPILER_PREREQS.md` (`--no-prelude`, `@NoHeapAlloc`/`@NoStackGrow`/`@NoWriteBarrierRec` enforcement, `@ExportName`, raw atomic/volatile ops, linker section attrs, `rt_asm` + `rt_sys` Linux x86_64) | 0 | Freestanding `rt_mem` + `rt_sys` compiles with 0 `libstdc++` symbols |
| **B1** | `ObjectModel/` + `StackMap/` + `Demangler/` | `packages/rt_obj/` linked as `.a` into `libcangjie-runtime.so` exporting `CJ_MCC_IsSubType`, `CJ_MCC_GetMTable`, `CJ_MCC_GetOrCreateTypeInfo`, `FindRow` | ~15,090 | Full runtime unit tests + reflection + StackMap stress pass |
| **B2** | `Heap/z/` + `Heap/Allocator/` + `Heap/shared/` | `packages/rt_zgc/` exporting ZGC barriers, TLAB, `MCC_New*`, `CJ_MCC_ArrayCopy*`, drivers, `ZJNICritical`, `LocalObjectAllocator` | ~43,686 | Full ZGC conformance + relocation/barrier stress + `cjcj` self-compile green |
| **B3** | `CJThread/` + `Mutator/` + `Sync/` + `Exception/` + `UnwindStack/` | `packages/rt_sched/` + `rt_eh` exporting `CJThread*`, `Handshake`, `Safepoint`, `CJ_MCC_Mutex*/Monitor*/Future*`, `MCC_ThrowException` | ~39,627 | Full concurrency, `std.sync`, `std.net` epoll, stack-overflow & EH suites green |
| **B4** | `Loader/` + `Base/` + `Common/` + `os/` + `<root>` C++ glue | `packages/rt_api/` + `rt_obj/loader.cj` + `rt_sys` -> **0 lines of C++ in `libcangjie-runtime.so`!** | ~31,800 | **Double-Bootstrap Gate**: Stage-1 `cjcj` builds `cjcj-runtime` -> Stage-2 `cjcj` linked ONLY against pure-Cangjie `libcangjie-runtime.so` (zero `libstdc++.so` in `ldd`!) builds `cjcj-runtime` cleanly |

### Stage C · Full C++-Free Self-Hosted `cjcj-runtime` + Zero-FFI `std.*` & Multi-Target Rollout

1. **Zero-FFI Compiler Flip**: Switch `CJRuntimeLowering.cpp` and `std.*` (`core`, `sync`, `runtime`, `collection`, `convert`, `unicode`, `math` per `STDLIB_FFI_MAP.md` Buckets A & B) from C-ABI `CJ_MCC_*`/`CalleeSavedStub` to direct `@RuntimeFn` calls + ThinLTO/CJO inlining.
2. **ABI Cleanup**:
   - Delete `CalleeSavedStub.S` (310 LOC/target, 72 stub wrappers eliminated!).
   - Clean `StoreBarrierBuffer` layout (`current` moves from `+824` to `+512`, eliminating C++ `std::mutex` padding across all threads).
   - Retain `C2NStub.S` / `N2CStub.S` strictly for external C-FFI (`@C`, `rt_sys`, Bucket D libs).
   - Keep `CangjieRuntimeApi` (`InitCJRuntime`, `RunCJTask`, `FiniCJRuntime`, etc.) as a thin `@C` embedder facade (`rt_api/embedder_c_api.cj`) for C/C++/ArkTS/host callers.
3. **Multi-Target Expansion**: Port the ~750-LOC `rt_asm` + ~1,200-LOC `rt_sys` Layer 0 shims to `aarch64-linux`, `aarch64-macos`, and `x86_64-windows` (Layers 1–4 are **100% target-independent pure Cangjie**!).

---

## 5 · Risk Matrix & Architectural Mitigations

| Risk | Severity | Mitigation |
|---|---|---|
| **Hidden heap allocations inside `@NoHeapAlloc` runtime paths** (closures, string interpolation, interface boxing, `ArrayList`, `throw`, varargs, `std.sync.Atomic*`) | Critical | Hard compiler gate: harden `ArenaNoHeapAllocChecker` / `ArenaStaticCallConstraints` (`ArenaRuntimeChecks.cj:86-119`) to also reject interface `INVOKE`, unverified external callees, and throwing overflow paths without `@OverflowWrapping`, plus raw `CPointer` atomics (`COMPILER_PREREQS.md` PR-2/PR-3) and CI `nm`/`objdump` check verifying 0 `MCC_New*` calls in `rt_mem`/`rt_obj`/`rt_zgc`/`rt_sched`. |
| **Recursive GC barriers, forced `N2CStub`, or safepoints in `rt_zgc` / `rt_sched`** | Critical | Hard compiler gate: extend `@NoWriteBarrierRec` to `@NoGCBarrier` covering ZGC read/load barriers (`load ptr addrspace(1)`), bypass `ArenaCFFIFuncWrapper` (`ArenaLatePasses.cj:350-494`) `CJ_MCC_N2CStub` wrapping on bare `@RuntimeFn` exports, and emit LLVM `gc-leaf-function` (`COMPILER_PREREQS.md` PR-1/PR-2); `rt_zgc` exclusively uses `RawAddr`/`ZPointer` (`UInt64` value structs, `addrspace(0)`), NEVER managed `addrspace(1)` references. |
| **Circular bootstrap dependency** (`cjcj` needs runtime to run; runtime needs `cjcj` to build) | High | Maintain binary-level ABI compatibility through all of Stage B so release N's `cjcj` (running on release N's runtime) compiles release N+1's `cjcj-runtime`. Enforce 2-stage bootstrap verification before retiring C++ sources. |
| **ThinLTO inlining vs dynamic `libcangjie-runtime.so` upgrades** | Medium | Support two link modes: static/LTO production builds inline Tier-1 `@RuntimeFn` bitcode for peak speed; dynamic `.so` builds call exported `@RuntimeFn` symbols directly (still Cangjie CC, still zero `C2NStub`/`CalleeSavedStub`!). |
| **Async-signal-safety (`SignalManager` / `SIGSEGV` stack overflow)** | Medium | Keep signal trampoline in `rt_sys` (`@NoHeapAlloc @NoStackGrow @SystemStack`, already in `Parser.cj:666`), using only lock-free atomic flags and `sigaltstack`. |
| **Compiler–Runtime struct offset drift** | Medium | Generate `CangjieRuntimeLayout.h` (or read directly from `rt_obj` `@C` structs) and run automated layout offset assertions in CI for every target triple. |

---

## 6 · FALSIFIED Premises & Verified Source Corrections

Per engineering discipline, the following misconceptions were directly falsified against `/root/cj_build/wt_007_rt_int/runtime/src/` and `/root/cj_build/wt_007_int/`:

1. **FALSIFIED: "Native object header is 16 bytes with a forwarding stateCode bit in `StateWord`."**
   - **Verified Truth**: `Common/BaseObject.h:124` (`static_assert(sizeof(BaseObject) == 8)`), `Common/StateWord.h:19-137` (`sizeof(StateWord) == 8`), and `CangjieRuntimeLayout.h:14-17` prove that **`BaseObject` is 8 bytes on BOTH 64-bit native AND Wasm32** (low 48 bits = `TypeInfo*`, high 16 bits = `ObjectState` with only `NORMAL = 0` and `INVISIBLE_OBJECT_BIT = 1 << 2`). **16 bytes is `MArray`'s header** (`StateWord@0` + `length@8`), not `BaseObject`. Furthermore, under ZGC there is **no forwarding bit in `StateWord`** — relocation forwarding lives entirely off-heap in `ZForwardingTable` (`Heap/z/zForwardingTable.hpp`).
2. **FALSIFIED: "`cjcj` has no bare-metal runtime annotations yet and must invent `@NoHeapAlloc`/`@NoStackGrow` from scratch."**
   - **Verified Truth**: `wt_007_int/packages/parse/src/Parser.cj:662-709` ALREADY parses five bare-metal annotations: `@NoHeapAlloc`, `@NoWriteBarrier`, `@NoWriteBarrierRec`, `@NoStackGrow`, and `@SystemStack`, and `wt_007_int/packages/codegen/src/EmitPackageIR.cj:421-456` ALREADY wires `ArenaNoHeapAllocChecker` and `ArenaNoWriteBarrierRecChecker`! Stage A/B compiler work therefore hardens, completes, and extends an existing foundation rather than starting from zero.
3. **FALSIFIED: "`StoreBarrierBuffer` has a clean fixed layout across platforms."**
   - **Verified Truth**: `Heap/z/zStoreBarrierBuffer.hpp:63-95` places `lastProcessedColor` (8 B) + `lastInstalledColor` (8 B) + `std::mutex basePointerLock` (40 B on x86_64 glibc) + `basePointers[32]` (256 B) = 312 B before `size_t current`, causing `StoreBarrierBufferABI::Current` to vary by C++ standard library (`824` on x86_64 glibc, `832` on AArch64 glibc, `848` on Apple arm64). Stage B must preserve this exact offset for hybrid ABI compatibility; Stage C reorders `current` to a target-independent `+512` (moving color/lock/basePointers after it) and replaces `std::mutex` with a 4–8 B `FutexMutex` (~32–36 B/thread saved).
