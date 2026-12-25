# `cjcj-runtime` Compiler Prerequisites & Zero-FFI Hook Architecture

> **Owner**: `@rt-compiler-hooks` (Compiler Prerequisites Architect)
> **Audited Snapshots** (read-only):
> - `cjcj` (`wt_007_int`): `beb14b7902`
> - `cjcj-llvm` (`wt_007_llvm_linkorder`): `3c365f026dcc`
> - Empirical compiler probe binary: `Cangjie Compiler: 0.0.6 (cjcj)` (`/tmp/v006_reg_sdk/sdk/cangjie/bin/cjc`, `x86_64-unknown-linux-gnu`)
> **Shared ABI Contract**: Aligns with `#371` (`@rt-arch`) package layers `L0..L4` (`rt_asm`, `rt_sys`, `rt_mem`, `rt_obj`, `rt_zgc`, `rt_sched`, `rt_api`, `rt_wasm`).

---

## 1. Executive Summary & Falsified Assumptions

Before proposing new compiler features, every candidate bare-metal / runtime primitive was audited directly against `wt_007_int` and `wt_007_llvm_linkorder` source code and empirically compiled/disassembled with `v0.0.6` `cjc`.

### Key Surprising Findings (Already Present vs. Broken/Missing)

1. **`cjcj` already parses, checks, and serializes 5 runtime annotations**: `@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrier`, `@NoWriteBarrierRec`, and `@SystemStack` (`packages/ast/src/Node.cj:726-730`, `packages/parse/src/Parser.cj:705-709`, `packages/sema/src/FFI/CFFICheck.cj:274-317,370-374`).
2. **`@C[align: N, packed, packed: N]` and `VArray<T, $N>` inside `@C struct` already work end-to-end in `v0.0.6`** (`CFFICheck.cj:145-227`, `ArenaCGTypeLayouts.cj:540-556`), up to `MAX_C_ALIGNMENT = 128` (`CFFICheck.cj:17-18`).
3. **Six hard blockers still prevent writing a real, safe, zero-FFI `cjcj-runtime` in pure Cangjie today**:
   - **Blocker 1 — Forced `CJ_MCC_N2CStub` on every exported `@C func`**: `ArenaCFFIFuncWrapper` (`ArenaLatePasses.cj:350-494`) unconditionally wraps every public `@C func` in a `"cjstub"` trampoline that tail-jumps to `CJ_MCC_N2CStub` (`AsmPrinter.cpp:5517`, `X86MCInstLower.cpp:3294-3360`). Exporting `CJ_MCC_NewObject` or `CJ_MCC_HandleSafepoint` from Cangjie is **currently impossible** without infinite stub recursion.
   - **Blocker 2 — No bare-metal / no-safepoint / no-barrier `@RuntimeFn` mode**: Managed `@NoHeapAlloc @NoStackGrow @FastNative` functions still receive `gc "cangjie"`, still emit `CJ_MCC_HandleSafepoint` on every loop (and on entry whenever `CJSpecificOpt::inferGCLeaf` rejects the body — which it does for `-O0`/`-O1`, any loop, any atomic/volatile, any callee call, >256 instructions, or PreLink LTO; `CJSpecificOpt.cpp:267-310`), and still undergo ZGC load-barrier lowering (`CJBarrierLowering.cpp:4710-4714`).
   - **Blocker 3 — Zero raw-pointer atomics, memory orderings, fences, or volatile ops**: `std.sync.Atomic*` are **heap-allocated `class` types** (rejected by `@NoHeapAlloc`) and their LLVM shim hardcodes `AtomicOrdering::SequentiallyConsistent` (`runtime_shim/cjselfhost_llvmshim.cpp:548-582`) with a bits-vs-bytes alignment bug (`IRBuilderIntrinsic.cj:806`). There are **no** `CPointer<T>` atomics, **no** memory fences, and **no** volatile reads/writes.
   - **Blocker 4 — Soundness holes in `@NoHeapAlloc` and `@NoWriteBarrierRec`**:
     - `ArenaStaticCallConstraints` (`ArenaRuntimeChecks.cj:86-119`) silently ignores indirect/virtual/interface calls (`ExprKind.INVOKE`), cross-package external callees with absent bodies, and default throwing arithmetic overflow helpers (`rt$CreateOverflowException_msg...` emitted without `@OverflowWrapping`).
     - `@NoWriteBarrierRec` checks **only write barriers** (`IRBuilderGC.cj:855,874,893`), allowing **ZGC load barriers** (`load ptr addrspace(1)` -> `CJ_MCC_LoadBarrierOnOopFieldPreloaded`) to pass silently inside GC code!
   - **Blocker 5 — No freestanding / `no-stdlib` mode**: `--no-prelude` (`Options.cj:245`) is strictly for compiling `std.core` itself; `PackageCheck.cj:515-530` hard-errors if `std.core.Object` is missing, `CPointer<T>` lives in `std.core`, every package emits `CJ_MCC_PackageInit*` / `cjmetadata_*` / reflection strings, and the driver unconditionally links `cjstart.o` + `libcangjie-runtime` + `-lstdc++` (`Gnu.cj:549`, `Linux_CJNATIVE.cj:182-208`).
   - **Blocker 6 — No bare-metal symbol/section/TLS/LLVM-intrinsic/inline-asm hooks**: `@SystemStack` is parsed/checked but **completely unlowered** in CodeGen/LLVM; `@Intrinsic` is hardcoded to 8 `std.*`/`ohos.*` packages (`IntrinsicKind.cj:782-797`, crashing CodeGen on other packages); no `@Section`, no unmangled global export/import, no `thread_local`, no `asm!`, and no generic `@LLVMIntrinsic(...)`.

---

## 2. Full Primitive & Capability Audit Matrix

Legend: **✅ Ready** (works today in `v0.0.6` & `wt_007_int`) · **⚠ Partial** (exists with concrete gaps/soundness holes) · **⛔ Missing** (absent or dead/unlowered).

| # | Primitive / Feature | Status | `wt_007_int` / `wt_007_llvm_linkorder` Anchors | `v0.0.6` Empirical Probe Result | Remaining Gap for `cjcj-runtime` |
|---|---|---|---|---|---|
| 1 | **`@NoHeapAlloc`** | ⚠ Partial | `Node.cj:726`, `Parser.cj:705`, `CFFICheck.cj:274-281`, `ArenaRuntimeChecks.cj:216-235`, `IRBuilderCall.cj:740,752`, `IRBuilderMemory.cj:738,773,854` | **Probe 2**: Rejects `Boxed()` & `AtomicUInt64(0)` (`rc=1`, exact diagnostic). **Probe 3**: `via_iface(d)` calling allocating `d.run()` **passes silently** (`rc=0`). **Probe 1**: `v + 1u64` emits `rt$CreateOverflowException_msg` **unflagged**. | Must reject `INVOKE`/indirect calls, unannotated external callees, and throwing overflow/bounds traps (or enforce `@OverflowWrapping` + non-throwing mode). Must propagate cross-package via CJO attribute. |
| 2 | **`@NoStackGrow`** | ✅ Ready (narrow) | `Node.cj:729`, `Parser.cj:708`, `CFFICheck.cj:301-308`, `Constants.cj:16`, `ArenaCGModuleDeclarations.cj:484` (`"cj-no-stack-grow"`), `CJSpecificOpt.cpp:808-810` | **Probe 1 & 8**: Emits `"cj-no-stack-grow"`, omits `CJ_MCC_StackCheck` (`rc=0`). | Suppresses only the function's own stack check; does **not** enforce callee `@NoStackGrow`, frame-size cap, or suppress safepoints (`Constants.cj:13-16`). |
| 3 | **`@NoWriteBarrier` / `@NoWriteBarrierRec`** | ⚠ Partial | `Node.cj:727-728`, `Parser.cj:706-707`, `CFFICheck.cj:283-299`, `ArenaRuntimeChecks.cj:237-255`, `IRBuilderGC.cj:855,874,893,999,1019,1173`, `IRBuilderMemory.cj:451`, `ArrayImpl.cj:535` | **Probe 6**: Rejects `a.next = Some(b)` (`rc=1`). **Probe 6b**: `let c = b.child; return c.tag` **passes silently** (`rc=0`) while emitting `load ptr addrspace(1)` lowered to a ZGC load barrier! | **No read-barrier check** (`@NoReadBarrier` / `@NoGCBarrier`)! Also shares `ArenaStaticCallConstraints` indirect/cross-package bypasses. |
| 4 | **`@SystemStack`** | ⛔ Unlowered | `Node.cj:730`, `Parser.cj:709`, `CFFICheck.cj:310-317`, `DeclTranslator.cj:237`, `ArenaFunctionInline.cj:554,885`, `ArenaClosureConversion.cj:1074`, `ArenaLatePasses.cj:153` | **Probe 1**: Compiles (`rc=0`), emits **0** LLVM attributes, still emits `CJ_MCC_StackCheck` + `CJ_MCC_HandleSafepoint`! | Completely unlowered in `packages/codegen/`, `llvm_passes/`, and `cjcj-llvm`. Needs stack-pivot thunk (`rt_asm`) or explicit OS-stack contract. |
| 5 | **`@FastNative`** | ⚠ Partial | `CFFICheck.cj:259-272`, `Constants.cj:12` (`"gc-leaf-function"`), `ArenaCGModuleDeclarations.cj:478-482`, `CJSpecificOpt.cpp:111-144,267-310`, `CGPkgContext.cj:164` | **Probe 1**: `foreign` `@FastNative` gets `"gc-leaf-function"` (direct `call`, no `C2NStub`). **Probe 8**: Managed `@OverflowWrapping @NoHeapAlloc @NoStackGrow @FastNative` gets `gc-leaf-function` **only** on loop-free/call-free/atomic-free `-O2` body (`wrap_leaf`); `wrap_loop` STILL emits `CJ_MCC_HandleSafepoint`! | Managed `@FastNative` cannot have loops, atomics, volatiles, helper calls, or `-O0`/`-O1`/PreLink LTO, and is excluded from small-aggregate register ABI (`CGPkgContext.cj:164`). |
| 6 | **`@C[align/packed]`** | ⚠ Partial (CJO drop + cap 128) | `CFFICheck.cj:17-18,145-227`, `DeclTranslator.cj:696-708`, `CjoDeclWriter.cj:646,693`, `CjoDeclLoader.cj:141`, `ArenaCGTypeLayouts.cj:540-556,1183-1209` | **Probe 7**: Same-package runs cleanly (`rc=0`): `Aligned64` = `64/64`, `PackedHdr` = `9/1`, `Packed4` = `12/4`. **`#402` (`@rt-sys-asm`)**: Across `.cjo` import, `@C[packed]` reverts `UInt32 + UInt64` from `12 B` to `16 B`! | (1) `CjoDeclWriter.cj:646,693` & `CjoDeclLoader.cj:141` only serialize `CUSTOM` annotations, silently dropping `AnnotationKind.C` `align`/`packed` args across `.cjo` imports; (2) `MAX_C_ALIGNMENT = 128u64` (`CFFICheck.cj:18`) blocks 4096-byte page-aligned structs. |
| 7 | **`@Intrinsic`** | ⚠ Package-locked | `ParseDecl.cj:672`, `ParserUtils.cj:931`, `IntrinsicKind.cj:470-797`, `TranslatorCall.cj:466`, `IntrinsicsDispatcher.cj:201` | **Probe 5b-1**: Headless `blackBox<T>` compiles in `rt.mem` (`rc=0`). **Probe 5b-2**: `readPointer` in `rt.mem` **crashes CodeGen** (`IllegalStateException: unsupported intrinsic kind: notIntrinsic`). | `LookupPackageIntrinsicKind` (`IntrinsicKind.cj:782-797`) hardcodes 8 package names. Cannot add runtime intrinsics in `rt_mem`/`rt_zgc` without extending lookup or adding `@LLVMIntrinsic("...")`. |
| 8 | **`CPointer<T>`** | ⚠ Partial | `IntrinsicKind.cj:13-14,522-525`, `IntrinsicsDispatcher.cj:102-147`, `IRBuilderMemory.cj:216-218` | **Probe 1, 7, 8, 9**: `read`, `write`, `+`, `isNull`, `toUIntNative`, casts work. **Probe 9**: `ptr.read(i)` emits `load i64, ptr ..., align 1`! **Probe 4b**: Missing under `--no-prelude`. | Needs natural/aligned load/store variants, volatile load/store, raw-pointer atomics, raw `addrspace(0) <-> addrspace(1)` ref bitcast intrinsics (barrier-free for GC), and builtin availability under freestanding mode. |
| 9 | **`VArray<T, $N>`** | ✅ Ready (minor gap) | `VArrayExprImpl.cj:60`, `IntrinsicsDispatcher.cj:515-558`, `GenerateInout` (`IntrinsicsDispatcher.cj:474-491`) | **Probe 7**: `WithVArray` (`VArray<UInt64, $4>` + `UInt32`) = `size=40 align=8` (`rc=0`). | Needs unchecked index access (or `@NoBoundsCheck` / `getUnchecked`/`setUnchecked`) so runtime hot loops don't emit `IndexOutOfBoundsException` throws; `inout` decay already works. |
| 10 | **Volatile & Atomic Ops** | ⛔ Missing (bare-metal) | `IRBuilderIntrinsic.cj:703-819`, `runtime_shim/cjselfhost_llvmshim.cpp:548-582`, `IRBuilderMemory.cj:231-238` | **Probe 2**: `AtomicUInt64(0)` rejected by `@NoHeapAlloc` (heap class). Shim hardcodes `SequentiallyConsistent` and passes bits (64) as `AlignBytes` (`IRBuilderIntrinsic.cj:806`). | Needs raw `CPointer<T>` atomic `load`/`store`/`swap`/`cas`/`casWeak`/`fetchAdd`/`fetchSub`/`fetchAnd`/`fetchOr`/`fetchXor` with explicit `MemoryOrder` (`Relaxed`/`Acquire`/`Release`/`AcqRel`/`SeqCst`), `atomicFence(order)`, `compilerFence()`, and `volatileRead`/`volatileWrite`. |
| 11 | **Linker Sections & Visibility** | ⛔ Missing | `EmitPackageIR.cj:1812` (internal `cjmetadata_*` only), `ArenaCGTypeInfos.cj:281,286` (internal `LLVMSetVisibility` only) | No user/runtime annotation exists in `Parser.cj:685-715`. | Needs `@Section("...")`, `@Visibility(hidden|protected|default)`, `@Linkage(weak|external_weak|internal)`, `@Cold`, `@Used` (`llvm.used`) for runtime metadata tables, cold slow paths, and linker script placement. |
| 12 | **Custom Symbol Names & Bare Export (`CJ_MCC_*`)** | ⛔ Blocked by N2CStub | `DeclTranslator.cj:342-344`, `ConstantsUtils.cj:112` (`"$real"`), `ArenaLatePasses.cj:350-494`, `CGModule.cj:41-50`, `AsmPrinter.cpp:5517`, `X86MCInstLower.cpp:3294-3360` | **Probe 1**: `@C public func CJ_MCC_ProbeExport` exports symbol `CJ_MCC_ProbeExport`, **but** disassembles to `sub $0x10,%rsp; mov CJStubGV,%r11; jmp CJ_MCC_N2CStub`! | Needs `@Export[name: "CJ_MCC_...", bare]` (or `@RuntimeFn[export: "..."]`) bypassing `ArenaCFFIFuncWrapper` (`N2CStub`), plus unmangled global export/import (`@ExportGlobal` / `foreign var`) and TLS (`@ThreadLocal`). |
| 13 | **Inline Assembly & LLVM Intrinsics** | ⛔ Missing | `packages/codegen/src/LLVM.cj` (no `LLVMGetInlineAsm`), `CJSpecificOpt.cpp:228-260` (inline leaf intrinsics exist in LLVM pass only) | Not in parser/sema/codegen. | Needs: (a) compiler intrinsics for `ctlz`/`cttz`/`ctpop`/`bswap`/`fshl`/`fshr`, `prefetch`, `pause`/`yield`, `trap`, `memcpy`/`memmove`/`memset`, `frameAddress`/`returnAddress`, `threadPointer`/`readReg(r15|x28)`; (b) optional constrained `asm` or tiny L0 `rt_asm/*.S` (<300 LOC/arch per `#374`). |
| 14 | **`no-stdlib` / Freestanding Mode** | ⛔ Missing | `Options.cj:245`, `OptionAction.cj:173`, `ImportLookup.cj:444`, `PackageCheck.cj:515-555`, `Gnu.cj:549`, `Linux_CJNATIVE.cj:182-208` | **Probe 4a/4b**: `--no-prelude` hard-errors `class 'Object' of package 'std/core' is not found`; `CPointer` undeclared. **Probe 1**: Even leaf staticlib pulls in `CJ_MCC_PackageInit*`, `CJ_MCC_ReadStaticRef`, `*.reflectStr`. | Needs `--freestanding` (or `--no-runtime` + `--no-prelude`): allow compiling without `std.core.Object`, expose compiler-builtin `CPointer`/`CType`/`sizeOf`/`alignOf`/`VArray`, suppress package-init/reflection/metadata emission, and suppress `cjstart.o`/`libcangjie-runtime`/`-lstdc++` in driver. |

---

## 3. Current C2N / N2C, Safepoint & Barrier Lowering Pipeline (Exact Code Paths)

Understanding why `cjcj-runtime` cannot simply be linked via `@C` / `foreign func` requires tracing all 5 codegen/LLVM layers in `wt_007_int` and `wt_007_llvm_linkorder`:

### 3.1 Managed → Native (`C2N`) Transition Cost & Mechanics

1. **CodeGen (`packages/codegen/src/ArenaCGModuleDeclarations.cj:480-482`)**:
   - `foreign func` without `@FastNative` receives LLVM function attribute `"cj2c"` (`Constants.cj:30`).
   - `foreign func` WITH `@FastNative` receives `"gc-leaf-function"` (`Constants.cj:12`) instead of `"cj2c"`.
2. **Pre-Opt LLVM Pass (`llvm_passes/lib/CJRuntimeLowering.cpp:1599-1609,1997-2000`)**:
   - Every `"cj2c"` function gets an internal global `<name>.CJStubGV` initialized to `&F` with `"cj-native"`, and (if provably FP-free at all call sites) metadata `!c2n-nofp-call-sites`.
3. **Statepoint Rewriting (`llvm_passes/lib/CJRewriteStatepoint.cpp:3424`)**:
   - Any call to a `"cj2c"` function is **not** a `gc-leaf-function`, so `CJRewriteStatepoint` wraps it in `@llvm.cj.gc.statepoint(...)`, spilling and recording all live `addrspace(1)` GC roots into the stackmap.
4. **Target MC Lowering (`wt_007_llvm_linkorder/llvm/lib/CodeGen/AsmPrinter/AsmPrinter.cpp:5509-5564`, `X86MCInstLower.cpp:3294-3360`, `CangjieAArch64AsmPrinter.cpp:286`)**:
   - `Callee->hasFnAttribute("cj2c")` triggers `tryGetCangjieStubCallNativeFunc` → redirects call through `CJ_MCC_C2NStub` (or `CJ_MCC_C2NStubNoFP` on Linux x86_64 when `CallFrameSize == 0` and `!c2n-nofp-call-sites`):
     ```asm
     movq  rt_slow_ext.CJStubGV(%rip), %r11
     pushq %r11
     pushq $0                 # OnStackParamSize
     callq CJ_MCC_C2NStubNoFP # saves mutator context, EnterSaferegion(), calls target, LeaveSaferegion() + poll
     ```
   - **Cost**: ~25–60 ns per call + register spills + **zero inlining** across the boundary + **impossible** to use before runtime/mutator TLS (`r15`/`x28`) is initialized!

### 3.2 Native → Managed (`N2C`) Transition on `@C` Exports

1. **CHIR Translation (`packages/chir/src/translate/DeclTranslator.cj:342-344`)**:
   - A defined `@C func Foo` has `CFFI_FUNC_SUFFIX` (`"$real"`, `ConstantsUtils.cj:112`) appended to its real body name.
2. **CHIR Wrapper Generation (`packages/chir/src/opt/ArenaLatePasses.cj:350-494`)**:
   - `ArenaCFFIFuncWrapper` creates a synthetic wrapper named `Foo` with `cffiWrapperKind = CFFI_WRAPPER_PUBLIC_STUB`, marks the real body `NO_INLINE` (`ArenaLatePasses.cj:480`) and `INTERNAL` (`line 482`).
3. **CodeGen (`packages/codegen/src/CGModule.cj:41-50`, `ArenaCGModuleDeclarations.cj:465-467,511`)**:
   - Wrapper `Foo` gets `"cjstub"` and **no** `gc "cangjie"`.
   - Real body `Foo$real` gets `"c2cj"` and **`gc "cangjie"`**.
4. **Target MC Lowering (`Function.h:1016-1017`, `AsmPrinter.cpp:5517`, `X86MCInstLower.cpp:3335-3346`)**:
   - Call from `"cjstub"` to `"c2cj"` is rewritten into a tail-jump to `CJ_MCC_N2CStub` (confirmed in Probe 1 disassembly of `CJ_MCC_ProbeExport`).
   - **Consequence**: Writing `CJ_MCC_*` or `CJ_MRT_*` in Cangjie with `@C` produces a broken stub that invokes `CJ_MCC_N2CStub` to enter itself.

### 3.3 Safepoints, Stack Growth Checks & ZGC Barriers

1. **Stack Check (`llvm_passes/lib/Transforms/Scalar/CJSpecificOpt.cpp:780-830`)**:
   - Runs on every `F.hasCangjieGC()` function unless `F.hasFnAttribute("gc-leaf-function")`, `F.hasFnAttribute("cj-no-stack-grow")`, or `F.hasFnAttribute("native-interface-fn")`.
   - Inserts `call cangjiegccc void @CJ_MCC_StackCheck()`, lowered in `CangjieX86MCInstLower.cpp:61-77` to a TLS `protectAddr` (`r15+40`) check + cold `CJ_MCC_StackGrowStub`.
2. **GC Leaf Inference (`CJSpecificOpt.cpp:111-144,267-310`)**:
   - `markfastCall` adds `"cj_fast_call"` only if **loop-free** and all callees are intrinsics/`cj-runtime`/`gc-leaf-function`.
   - `inferGCLeaf` adds `"gc-leaf-function"` only if `OptLevel >= 2`, `!CangjieLTOPreOpt`, `cj_fast_call`, loop-free, `<= 256` instructions, `<= 256B` static alloca, **zero atomics**, **zero volatiles**, **zero calls** (beyond `isInlineLeafIntrinsic`), and **zero AS1 managed ref accesses**.
3. **Safepoint Placement (`llvm_passes/lib/PlaceSafepoints.cpp:1660-1675`)**:
   - Runs on every `gc "cangjie"` function unless `gc-leaf-function` or `cj_fast_call`. Inserts entry poll + strip-mined loop backedge polls (`CJ_MCC_HandleSafepoint`).
4. **Barrier Lowering (`wt_007_llvm_linkorder/llvm/lib/CodeGen/CJBarrierLowering.cpp:4707-4760`)**:
   - Runs on every `F.hasCangjieGC()` function (`line 4710`: `if (!F.hasCangjieGC()) return Changed;`).
   - Materializes ZGC load barriers (`CJ_MCC_LoadBarrierOnOopFieldPreloaded`) on all `load ptr addrspace(1)` and ZGC store barriers (`CJ_MCC_StoreBarrierOnHeapField`) on all `store ptr addrspace(1)` / `llvm.cj.gcwrite.*`.
5. **Wasm32 Shadow Roots (`llvm_passes/lib/CJWasmRoots.cpp:176-187`)**:
   - `siteMayCollect(CB)` returns `true` for **every non-intrinsic call** (`!Callee || !Callee->isIntrinsic()`), explicitly ignoring `NoStackGrow`, `FastNative`, and `gc-leaf-function`! Every call from Wasm32 managed code into a runtime helper therefore forces `CjwRootFrame` shadow-stack spills unless taught to recognize a no-GC-allocation runtime leaf attribute.

---

## 4. Target Design: `@RuntimeFn` & Zero-FFI Direct Cangjie Runtime Calls

To simultaneously achieve **(a) safe, self-hosted `cjcj-runtime` (zero recursive barriers, zero recursive safepoints, zero `N2CStub`)** and **(b) zero-FFI `stdlib` → `cjcj-runtime` calls (direct register ABI, zero `C2NStub`, cross-module CJO/ThinLTO inlinable)**, we introduce one cohesive compiler mechanism: **`@RuntimeFn`**, backed by clean LLVM attributes and pass contracts.

### 4.1 Surface Syntax & Modes

```cj
// Mode A — Pure Leaf Runtime Function (zero-FFI, zero-safepoint, zero-barrier, inlinable)
// Used by: ZGC fast paths, TLAB bump, forwarding probe, StackMap FindRow, rt_mem atomics,
//          zero-FFI stdlib fast paths (String/UTF-8/Array/HashMap/Sync fast paths).
@RuntimeFn                     // shorthand for @RuntimeFn[leaf]
@Frozen                        // optional: export CHIR body in CJO for cross-package inlining!
public func zgcLoadBarrierFast(slot: CPointer<UInt64>, badMask: UInt64): UInt64 { ... }

// Mode B — Safepoint-Capable Runtime Entrypoint (NO C2NStub, caller STILL emits statepoint!)
// Used by: CJ_MCC_NewObject slow path, ZGC relocation/page-alloc slow path,
//          CJ_MCC_HandleSafepoint, CJ_MCC_MutexLockSlowPath, CJThread park/yield.
@RuntimeFn[maySafepoint, export: "CJ_MCC_NewObject"]
public func cjMccNewObject(ti: CPointer<Unit>, size: UInt32): CPointer<Unit> { ... }

// Mode C — Bare C-ABI / Compiler-Hook Export (exact unmangled symbol, ZERO N2CStub!)
// Optional `cc: cangjiegc` for special CallingConv::CangjieGC hooks (StackCheck/HandleSafepoint).
@RuntimeFn[export: "CJ_MCC_StackCheck", cc: cangjiegc]
public func cjMccStackCheck(): Unit { ... }

@RuntimeFn[export: "CJ_MRT_Init", cc: c]
public func cjMrtInit(cfg: CPointer<RuntimeConfig>): Int32 { ... }
```

### 4.2 Exact Semantics & Compiler Contracts per Mode

| Property | `@RuntimeFn` (default `leaf`) | `@RuntimeFn[maySafepoint]` | Ordinary Managed `func` | `foreign func` | `@FastNative foreign func` |
|---|---|---|---|---|---|
| **Static enforcement** | `@NoHeapAlloc` + `@NoStackGrow` + `@NoGCBarrier` (read **&** write!) + `@OverflowWrapping` (no implicit throws) + rejects `INVOKE`/indirect/unverified calls | Same **except** allowed to call other `@RuntimeFn[maySafepoint]` / OS syscalls (still `@NoHeapAlloc` + `@NoGCBarrier` + `@NoStackGrow` inside its own body!) | None | C ABI only | C ABI only |
| **LLVM `gc` attribute on callee** | **NONE** (omits `gc "cangjie"`) | **NONE** (omits `gc "cangjie"`) | `gc "cangjie"` | None | None |
| **LLVM function attributes** | `nounwind "cj-runtime" "cj-runtime-leaf" "gc-leaf-function" "cj-no-stack-grow"` | `"cj-runtime" "cj-no-stack-grow"` (deliberately **omits** `"gc-leaf-function"`) | `"frame-pointer"="all" "no-realign-stack"` | `"cfunc" "cj2c"` | `"cfunc" "gc-leaf-function"` |
| **Calling Convention** | Native Cangjie register ABI (incl. small-aggregate register ABI in `CGPkgContext.cj:146`!) | Direct C / `CangjieGC` (configurable via `cc:`) | Cangjie ABI | C ABI + `C2NStub` | C ABI |
| **Caller `C2NStub` (`Enter/LeaveSaferegion`)** | **ZERO** | **ZERO** | ZERO | **YES (`CJ_MCC_C2NStub`)** | ZERO |
| **Callee `N2CStub` (`ArenaCFFIFuncWrapper`)** | **ZERO** | **ZERO** | N/A (`YES` for `@C`) | N/A | N/A |
| **Caller `gc.statepoint` / StackMap** | **ZERO** (`gc-leaf-function`) | **YES** (so GC can scan/relocate caller roots!) | YES | YES | ZERO |
| **Wasm32 Caller `CjwRootFrame` spill** | **ZERO** (`CJWasmRoots.cpp` skips `"cj-runtime-leaf"`) | YES (callee may trigger Wasm GC) | YES | YES | YES (currently) |
| **Callee internal safepoints & stack checks** | **ZERO** (even with loops, atomics, helper calls, `-O0`!) | **ZERO** (no recursive safepoints inside GC/scheduler!) | YES | N/A | N/A |
| **Callee internal ZGC load/store barriers** | **ZERO** (`!F.hasCangjieGC()` skips `CJBarrierLowering`) | **ZERO** (`!F.hasCangjieGC()` skips `CJBarrierLowering`) | YES | N/A | N/A |
| **Cross-package CJO / ThinLTO inlining into managed caller** | **Loop-free only** pre-`PlaceSafepoints` (looping bodies stay out-of-line `gc-leaf-function` or inline post-`CJRewriteStatepoint`); **never** reverse-inlines `gc "cangjie"` into `@RuntimeFn` | Only into other `@RuntimeFn`; **never** into `gc "cangjie"` | YES (`@Frozen`) | **NO** | **NO** |

### 4.3 Soundness Proof & Inlining Invariants for `@RuntimeFn`

When a managed `gc "cangjie"` function (e.g. `std.core.String.indexOf` or `Array.copyTo`) calls an `@RuntimeFn` `@Frozen` helper, four strict compiler-enforced invariants guarantee GC soundness:

1. **No AS1 barrier leakage**: `@NoGCBarrier` statically guarantees the `@RuntimeFn` body contains zero `addrspace(1)` loads/stores (`llvm.cj.gcread.*` / `gcwrite.*` / AS1 `LoadInst`/`StoreInst`), operating solely on scalars, `@C`/value `struct`s, `VArray`s, and `addrspace(0)` `CPointer<T>`. Inlining a loop-free `@RuntimeFn` leaf into a `gc "cangjie"` caller therefore **cannot** accidentally trigger `CJBarrierLowering` on runtime pointer operations.
2. **No hidden allocation / relocation**: `@NoHeapAlloc` (hardened in PR-2 to reject indirect calls, unannotated externals, and implicit throws) guarantees the body cannot trigger GC or relocate caller roots.
3. **Loop-Safepoint vs. `rawPayloadPtr(obj)` Soundness Invariant**:
   - **Hazard**: When a `@RuntimeFn` (`gc ""`) is inlined via CHIR `@Frozen` or pre-`PlaceSafepoints` ThinLTO into a `gc "cangjie"` caller, its cloned basic blocks inherit the caller's `gc "cangjie"`. Per `PlaceSafepoints.cpp:1660-1675`, `PlaceSafepoints` WILL insert a backedge safepoint poll inside any inlined loop. Because `rawPayloadPtr(obj)` (`addrspace(0)`) is invisible to `CJRewriteStatepoint`, if ZGC relocates `obj` at that backedge poll, the inlined loop would continue accessing the stale pre-relocation raw address!
   - **Hard Compiler Rule (enforced in PR-1 & PR-9)**:
     - **Pre-`PlaceSafepoints` inlining (CHIR `@Frozen` / pre-statepoint LLVM inliner)** of `@RuntimeFn` into a `gc "cangjie"` caller is **strictly restricted to loop-free bodies** (verified via `hasLoopInCangjieFunc` / CHIR CFG backedge check; e.g. TLAB bump, bitops, uncontended lock CAS, `TypeInfo` pointer equality).
     - **Looping `@RuntimeFn` leaves taking `rawPayloadPtr(obj)`** (e.g. UTF-8 scan, `String.indexOf`, bulk `ArrayCopy`) MUST NOT be inlined before `CJRewriteStatepoint`: they either remain **out-of-line `gc-leaf-function` calls** (zero statepoint, zero `C2NStub`, bounded chunk size so ZGC cannot relocate `obj` during the call while the caller keeps the `addrspace(1)` base live across the call, or inlined only in a **post-`CJRewriteStatepoint`** pass), OR use **chunked loops** at the managed caller level (e.g. 4 KiB chunks) that re-derive `rawPayloadPtr(obj)` from the relocated `addrspace(1)` base after each chunk's safepoint!
   - Long/unbounded runtime loops (e.g., concurrent mark/sweep) run on dedicated GC threads or as `@RuntimeFn[maySafepoint]` with explicit manual safepoint/handshake checks.
4. **No Reverse GC-Strategy Infection (`InlineFunction.cpp:2758-2765`)**:
   - **Hazard**: In `wt_007_llvm_linkorder/llvm/lib/Transforms/Utils/InlineFunction.cpp:2758-2765`, if a `gc ""` caller (`@RuntimeFn`) ever inlines a `gc "cangjie"` callee, LLVM silently executes `Caller->setGC(CalledFunc->getGC())`, infecting the `@RuntimeFn` with `gc "cangjie"` and re-enabling `CJBarrierLowering` + `PlaceSafepoints` inside GC/scheduler code!
   - **Hard Compiler Rule (enforced in PR-1 & PR-2)**:
     - **Static Sema/CHIR rule**: `@RuntimeFn` functions are **strictly forbidden** from calling any non-`@RuntimeFn` managed (`gc "cangjie"`) function (admitted callees are strictly other `@RuntimeFn` functions, `@FastNative foreign` functions, and whitelisted bare-metal intrinsics).
     - **LLVM IR Verifier gate (`CJIRVerifier.cpp`)**: Add a mandatory fail-closed invariant check asserting that **every defined function carrying `"cj-runtime"` satisfies `!F.hasGC()`** (aborting compilation immediately if any pass ever propagates `gc "cangjie"` onto a runtime function).

---

## 5. Ordered Compiler PR Roadmap (Stage A → Stage B → Stage C)

Every PR below has exact `file:line` targets in `cjcj` (`wt_007_int`) and `cjcj-llvm` (`wt_007_llvm_linkorder`), strictly respecting the `cjcj-llvm` invariant (**0-line diff** on `PassBuilder.cpp`, `PassBuilderPipelines.cpp`, `PassRegistry.def`).

### Stage A — Minimum Viable Self-Hosted Runtime (`rt_wasm` PoC & Native Unit Prototypes)

These 4 PRs unblock compiling and linking `rt_wasm` (1:1 replacement for `CjWasmHeap.c`) and native `rt_mem`/`rt_obj`/`rt_zgc`/`rt_sched` without C++ glue:

#### PR-1: `@RuntimeFn` Core Plumbing & Bare Symbol Export (Zero `C2NStub` / Zero `N2CStub`)
- **Priority**: P0 (Critical Path — directly actionable by `opus_w5_rt_cc_hooks`)
- **Scope (`cjcj` only — 0 `cjcj-llvm` diff required!)**:
  1. **AST / Parse**: Add `AnnotationKind.RUNTIME_FN` (`packages/ast/src/Node.cj:731,774`, `packages/parse/src/Parser.cj:667,710`, `packages/parse/src/ASTHasher.cj:1062`), parsing optional args `leaf`, `maySafepoint`, `export: "<sym>"`, `cc: c|cangjiegc|cj`, `noInline`, `saveCalleeRegs` (emits `CallingConv::PreserveAll` / `CangjieGC` callee-save mask, enabling Stage C `rt_eh` to retire `CalleeSavedStub` on `CJ_MCC_ThrowException`, `#398`).
  2. **Sema**: Add `CheckAnnoRuntimeFn` in `packages/sema/src/FFI/CFFICheck.cj:318,375`:
     - Automatically enables `NO_HEAP_ALLOC`, `NO_STACK_GROW`, `NO_WRITE_BARRIER_REC`, `NO_READ_BARRIER_REC` (PR-2), and `OVERFLOW_WRAPPING`.
     - **Forbids calling any non-`@RuntimeFn` managed (`gc "cangjie"`) function** from inside a `@RuntimeFn` body (preventing reverse GC-strategy infection via `InlineFunction.cpp:2758-2765`).
     - Validates `export: "<sym>"` is a non-empty valid symbol identifier on top-level non-generic functions.
  3. **CHIR**: Add `Attribute.RUNTIME_FN`, `Attribute.RUNTIME_FN_MAY_SAFEPOINT`, `Attribute.BARE_EXPORT` (`packages/chir/src/Enums.cj:162,217`, `CHIRSerializationFormat.cj:235,291`, `DeclTranslator.cj:238`).
     - In `ArenaCFFIFuncWrapper` (`packages/chir/src/opt/ArenaLatePasses.cj:377`): **skip wrapper creation** whenever `Attribute.BARE_EXPORT` or `Attribute.RUNTIME_FN` is set, and emit the exact `export` symbol name without `$real` suffix (`DeclTranslator.cj:342`).
     - In `ArenaFunctionInline.cj:882-896`: forbid inlining a `@RuntimeFn` containing any loop into a non-`@RuntimeFn` (`gc "cangjie"`) caller.
  4. **CodeGen (`packages/codegen/src/ArenaCGModuleDeclarations.cj:465-512`, `packages/codegen/src/ApplyImpl.cj:196-200`)**:
     - For `Attribute.RUNTIME_FN`:
       - Do **NOT** call `SetCangjieGC(fn)` (`line 511`) — omits `gc "cangjie"`, automatically disabling `CJBarrierLowering`, `PlaceSafepoints`, `CJRewriteStatepoint`, and `CJSpecificOpt::insertStackCheck` inside the body!
       - Emit `"cj-runtime"`, `"cj-no-stack-grow"`, and (unless `maySafepoint`) `"gc-leaf-function"` + `"cj-runtime-leaf"` + `nounwind`.
       - Mark looping `@RuntimeFn` functions `noinline` (or gate them in pre-`PlaceSafepoints` LTO inlining) when visible to managed callers so `PlaceSafepoints` can never inject a backedge poll across an inlined `rawPayloadPtr`.
       - Do **NOT** emit `"cj2c"`, `"c2cj"`, or `"cjstub"`.
       - **Indirect `CFunc` / bare `@RuntimeFn` function-pointer calls (`#400`, `@rt-sched-design`)**: `ApplyImpl.cj:196-200` (`AddAttributeForWrapper`) unconditionally wraps EVERY indirect `CFunc<(...) -> ...>` call in a `noinline` `"cj2c"` trampoline (`CJ_MCC_C2NStub`), which would recursively corrupt saferegion/lock state inside `HandshakeOperation::executeOn` and `ZRuntimeCallbacks` (`DESIGN.md:235`). Add a bare/leaf function-pointer type (`@FastNative CFunc<...>` / `RuntimeFnPtr<...>`) or skip the `"cj2c"` wrapper inside `@RuntimeFn` bodies so indirect calls emit a direct `call %fnptr(...)` with zero `C2NStub`!
       - Allow `IsRegisterABICandidate` (`packages/codegen/src/CGPkgContext.cj:164`) for internal/non-exported `@RuntimeFn` functions.
       - Set `CallingConv::CangjieGC` when `cc: cangjiegc` is requested (for `CJ_MCC_StackCheck` / `CJ_MCC_HandleSafepoint`).
  5. **Wasm32 Pass (`llvm_passes/lib/CJWasmRoots.cpp:182-187`)**:
     - Update `siteMayCollect(CB)` to return `false` when `Callee->hasFnAttribute("cj-runtime-leaf")`, eliminating `CjwRootFrame` shadow-stack spills across zero-FFI Wasm runtime leaf calls.
  6. **IR Verifier (`llvm_passes/lib/CJIRVerifier.cpp:443,1418,3489`, `ManagedABIGateVerifier.cpp:500`)**:
     - Admit `"cj-runtime-leaf"` and `"cj-runtime"` definitions alongside `"cjstub"` / `"c2cj"`.
     - **Fail-closed GC-infection assertion**: verify that every defined function with `"cj-runtime"` has `!F.hasGC()` (catching any accidental `InlineFunction.cpp:2758-2760` GC propagation!).
- **Verification (Red-to-Green)**:
  - Unit + IR test: `@RuntimeFn[export: "CJ_MCC_TestAlloc"]` emits symbol `CJ_MCC_TestAlloc` with **zero** `CJ_MCC_N2CStub`, **zero** `gc "cangjie"`, **zero** `CJ_MCC_StackCheck`, **zero** `CJ_MCC_HandleSafepoint` even with a `while` loop; managed caller calls it directly with **zero** `CJ_MCC_C2NStub` and **zero** `gc.statepoint` (and **with** `gc.statepoint` when `maySafepoint` is set!).
  - Negative soundness tests: (a) `@RuntimeFn` calling a regular managed function fails Sema/CHIR; (b) IR verifier rejects a `"cj-runtime"` definition that carries `gc "cangjie"`.
  - Wasm32 IR test: managed caller calling `@RuntimeFn` leaf does not push `CjwRootFrame`.

#### PR-2: Harden `@NoHeapAlloc` & Add `@NoGCBarrier` (Read + Write Barrier Static Soundness)
- **Priority**: P0 (Safety Gate for all `rt_zgc` / `rt_sched` / `rt_wasm` code)
- **Scope (`cjcj` only)**:
  1. **Close `@NoHeapAlloc` / `@NoWriteBarrierRec` bypasses** in `packages/chir/src/ArenaRuntimeChecks.cj:86-119`:
     - Flag `ExprKind.INVOKE`, `TRY_INVOKE`, and indirect `APPLY` (non-`ARENA_FUNCTION` callee, e.g. closure/func-ptr) as violations inside `@NoHeapAlloc` / `@NoGCBarrier` unless the target is a `@C` / `@RuntimeFn` function pointer.
     - For cross-package external callees (`pkg.GetBody(callee).isNone()` at `line 109`): require the imported `FuncSlot` to carry `Attribute.NO_HEAP_ALLOC` (serialized in CJO!) or `Attribute.FAST_NATIVE` / `Attribute.RUNTIME_FN`; otherwise emit a compile error!
     - Flag `ExprKind.RAISE_EXCEPTION` and overflow/bounds/division-by-zero throw helpers (`OVERFLOW_THROWING_*`, checked `VARRAY_GET`/`SET`, `ARRAY_GET`/`SET`, `rt$CreateArithmeticException_msg`) inside `@NoHeapAlloc`.
     - **Field-confirmed gaps (`#389` `@rt-verifier`, `#395` `@rt-zgc-design`, `#402` `@rt-sys-asm`)**: (a) Implicit `@C struct` field default initializers cannot carry `@OverflowWrapping`, so they currently emit cold `rt$CreateOverflowException_msg`; allow `@OverflowWrapping` on `struct`/package declarations (or default to wrapping in `--freestanding` / `@RuntimeFn` modules). (b) Integer division by a **proven non-zero constant** (e.g. `/ 12u64` in `rt_zgc`) still emits a cold `rt$CreateArithmeticException_msg` check; fold constant non-zero divisor guards out in CHIR/CodeGen (and provide trap-on-zero / unchecked div in `@RuntimeFn`). (c) Unspecialized generic `T <: CType` functions (e.g. `RawPtr<T>.read()`) emit a polymorphic fallback body with `llvm.cj.alloca.generic` + generic payload intrinsic (rejected by `@NoHeapAlloc` & `@NoWriteBarrierRec` unless `@Frozen` forces monomorphization); automatically monomorphize (omit polymorphic fallback body for) `@RuntimeFn` / `@NoHeapAlloc` generics constrained by `T <: CType`!
  2. **Add Read-Barrier Enforcement (`@NoReadBarrier` / `@NoGCBarrier`)**:
     - Hook `CheckNoGCBarrier()` into ALL read-barrier emission points in `packages/codegen/src/IRBuilderGC.cj` (`CallGCRead`, `CallGCReadStaticRef`, `CallGCReadWeakRef`, `CallGCReadAgg`, `CallGCReadStaticAgg`) AND any AS1 `LoadInst` of `ptr addrspace(1)` in `packages/codegen/src/MemoryExprDispatcher.cj` (which `CJBarrierLowering.cpp:4714` materializes into a ZGC load barrier!).
     - `@RuntimeFn` implies `@NoGCBarrier` (both read and write).
- **Verification (Red-to-Green)**:
  - Probe 3 (`via_iface` calling allocating `d.run()`) MUST fail compile (`rc != 0`).
  - Probe 6b (`let c = b.child; return c.tag` under `@NoGCBarrier`) MUST fail compile (`rc != 0`).
  - Probe 1 (`v + 1u64` without `@OverflowWrapping` under `@NoHeapAlloc`) MUST fail compile (`rc != 0`).

#### PR-3: Raw-Pointer Atomics, Memory Orderings, Fences & Volatile Intrinsics
- **Priority**: P0 (Unblocks lock-free ZGC forwarding table, `StateWord`, Chase-Lev deque, Handshake, FutexMutex)
- **Scope (`cjcj` only)**:
  1. **Fix LLVM Shim (`runtime_shim/cjselfhost_llvmshim.cpp:548-582`, `packages/codegen/src/LLVM.cj:429-436`)**:
     - Add `unsigned Ordering` (and `FailureOrdering`, `bool IsWeak`) parameters to `LLVMSelfhostCreateAtomicCmpXchg`, `LLVMSelfhostCreateAtomicRMW`, `LLVMSelfhostCreateAtomicLoad`, `LLVMSelfhostCreateAtomicStore` (mapping `0=Monotonic/Relaxed`, `1=Acquire`, `2=Release`, `3=AcqRel`, `4=SeqCst`).
     - Fix the existing alignment bug at `packages/codegen/src/IRBuilderIntrinsic.cj:806`: use `sizeInBits / 8` (bytes, not bits!).
     - Add `LLVMSelfhostCreateFence(LLVMBuilderRef, unsigned Ordering, bool SingleThread)` and `LLVMSelfhostCreateVolatileLoad` / `LLVMSelfhostCreateVolatileStore`.
  2. **Add Raw-Pointer Intrinsics (`packages/chir/src/IntrinsicKind.cj`, `packages/codegen/src/IntrinsicsDispatcher.cj`, `IRBuilderIntrinsic.cj`)**:
     - `ptrAtomicLoad<T>(ptr: CPointer<T>, order: Int32): T`
     - `ptrAtomicStore<T>(ptr: CPointer<T>, val: T, order: Int32): Unit`
     - `ptrAtomicSwap<T>(ptr: CPointer<T>, val: T, order: Int32): T`
     - `ptrAtomicCas<T>(ptr: CPointer<T>, expected: T, desired: T, succOrder: Int32, failOrder: Int32): Bool` (and `ptrAtomicCasVal<T>` returning `(T, Bool)` — critical for lock-free CAS retry loops without re-loading!)
     - `ptrAtomicCasWeak<T>(...)`
     - `ptrAtomicFetchAdd/Sub/And/Or/Xor<T>(ptr: CPointer<T>, val: T, order: Int32): T`
     - `atomicFence(order: Int32): Unit`, `compilerFence(order: Int32): Unit`
     - `ptrVolatileRead<T>(ptr: CPointer<T>): T`, `ptrVolatileWrite<T>(ptr: CPointer<T>, val: T): Unit`
     - `ptrReadAligned<T>(ptr: CPointer<T>, idx: Int64): T` / `ptrWriteAligned<T>(...)` (emitting natural ABI alignment instead of `align 1` from `IRBuilderMemory.cj:218`!).
     - `ptrFromAddr<T>(addr: UIntNative): CPointer<T>` (LLVM `inttoptr`; currently `CPOINTER_INIT1` at `IntrinsicsDispatcher.cj:108-118` only casts pointer-like `CPointer`/`CFunc` inputs, confirmed in `#400` `@rt-sched-design`).
  3. **Unlock Package Intrinsic Scope**: Allow `rt.*` packages (or any package compiled with `--enable-rt-intrinsics` / headless intrinsics in `IntrinsicKind.cj:470-477`) to declare these `@Intrinsic` functions cleanly without crashing `IntrinsicsDispatcher.cj:201`.
- **Verification (Red-to-Green)**:
  - Unit + IR test: `ptrAtomicCas` on `CPointer<UInt64>` inside `@RuntimeFn` emits `cmpxchg ptr %p, i64 %exp, i64 %des acq_rel acquire` (not `seq_cst`, zero heap alloc!).
  - `atomicFence(2)` emits `fence release`; `compilerFence(4)` emits `fence syncscope("singlethread") seq_cst`.
  - `ptrVolatileRead` emits `load volatile i64, ptr %p, align 8`.

#### PR-4: Freestanding Compilation Mode (`--freestanding` / `--no-runtime`)
- **Priority**: P0 (Unblocks building `rt_wasm` and `libcjcj-runtime.a` with zero circular dependency on `std.core` or C++ `libcangjie-runtime`)
- **Scope (`cjcj` only)**:
  1. **Options (`packages/option/src/Options.cj:245`, `OptionEnums.cj:27`, `OptionAction.cj:173`)**:
     - Add `--freestanding` (implies `--no-prelude`, `--disable-reflection`, no implicit `std.core` / `libcangjie-runtime` dependency).
  2. **Sema (`packages/sema/src/TypeCheckExpr/PackageCheck.cj:515-555`, `packages/modules/src/ImportLookup.cj:444`)**:
     - When `freestanding` is true: skip `CheckCHIRClassDependencies` (`std.core.Object` requirement), synthesize compiler-builtin `CPointer<T>`, `CType`, `Unit`, `Nothing`, `VArray`, `sizeOf`, `alignOf`, `zeroValue` (or load a tiny zero-runtime `rt_builtin.cjo` that has zero `Object`/heap dependency).
  3. **CodeGen (`packages/codegen/src/EmitPackageIR.cj`)**:
     - Suppress `CJ_MCC_PackageInitBegin`/`Complete`/`Abort`/`Fail` wrappers, `<pkg>.cjstring.materialize.*` helpers, `cjmetadata_*` registration tables, and `*.reflectStr` globals in `--freestanding` packages that have no managed classes/globals.
     - **Field-confirmed bug (`#387`, `@rt-wasm-selfhost`)**: Without suppressing `cjstring.materialize.*` (which emits `@llvm.cj.malloc.array` → `CJ_MCC_NewArray*`), exporting `@C public func CJ_MCC_NewArray*` returning `UInt32` in the same Wasm32 runtime module collides by symbol name in `CJRuntimeLowering` and crashes `opt` (`CallBase::setCalledFunction: Assertion getType() == FTy->getReturnType() failed`). Suppressing `cjstring.materialize.*` in `--freestanding` eliminates this collision completely!
  4. **Driver (`packages/driver/src/Gnu.cj:549`, `Linux_CJNATIVE.cj:182-208`, `Darwin_CJNATIVE.cj:191`, `MachO.cj:497`)**:
     - Under `--freestanding` (or `--no-runtime`): do NOT link `cjstart.o`, `-l:libcangjie-runtime.{a,so}`, `-l:libcangjie-thread.a`, or `-lstdc++`.
- **Verification (Red-to-Green)**:
  - Compile `rt_wasm` (`wasm_heap.cj` + `wasm_gc.cj` + `wasm_roots.cj`) with `cjc --freestanding --target=wasm32-wasi --output-type=staticlib` and verify `nm` shows **zero** `CJ_MCC_PackageInit*`, **zero** `CJ_MCC_HandleSafepoint`, **zero** `CJ_MCC_N2CStub`, and **zero** `std.core` undefined symbols!

---

### Stage B — Native x86_64 / AArch64 Incremental Self-Hosting (`rt_sys`, `rt_mem`, `rt_obj`, `rt_zgc`, `rt_sched`)

These 4 PRs unblock replacing C++ `cangjie-runtime` modules incrementally with ABI-compatible native Cangjie objects:

#### PR-5: Bare-Metal Hardware & LLVM Intrinsics (`bitops`, `prefetch`, `pause`, `bulk-mem`, `tls-reg`)
- **Priority**: P1 (Needed by ZGC colored-pointer bit ops, mark-stack prefetch, handshake spin-wait, TLAB zeroing, TLS `r15`/`x28` access)
- **Scope (`cjcj` only)**:
  1. Add `@Intrinsic` lowering in `packages/chir/src/IntrinsicKind.cj` + `packages/codegen/src/IntrinsicsDispatcher.cj` + `IRBuilderIntrinsic.cj`:
     - Bit ops: `ctlz<T>`, `cttz<T>`, `ctpop<T>`, `bswap<T>`, `rotateLeft<T>`, `rotateRight<T>` → `llvm.{ctlz,cttz,ctpop,bswap,fshl,fshr}` (coordinate with `@opt-chir-codegen` so stdlib & runtime share identical `IntrinsicKind`s!).
     - Memory bulk ops (non-safepoint raw AS0): `rawMemcpy`, `rawMemmove`, `rawMemset`, `rawMemcmp` → `llvm.{memcpy,memmove,memset}.p0.i64` (unlocks TLAB 8 KiB progressive zeroing without C-FFI!).
     - CPU hints & traps: `cpuPause()` → `llvm.x86.sse2.pause` / `llvm.aarch64.hint(1)` / nop on wasm; `prefetchRead(ptr, locality)` / `prefetchWrite(ptr, locality)` → `llvm.prefetch`; `trap()` → `llvm.trap`; `unreachable()` → LLVM `unreachable`; `likely(b)` / `unlikely(b)` → `llvm.expect.i1`.
     - Runtime register/frame intrinsics: `readThreadLocalDataPtr()` → inline asm / `llvm.read_register.i64(!"r15")` (x86_64) / `!"x28"` (aarch64) matching `CangjieX86MCInstLower.cpp:30`; `frameAddress(level)` / `returnAddress(level)` → `llvm.frameaddress` / `llvm.returnaddress`.
     - **Wasm32 target intrinsics (`#387`, `@rt-wasm-selfhost`)**: `wasmMemorySize(memIdx: UInt32): UInt32` → `llvm.wasm.memory.size.i32`, `wasmMemoryGrow(memIdx: UInt32, delta: UInt32): UInt32` → `llvm.wasm.memory.grow.i32`, and Wasm EH `.tagtype __cpp_exception` + `llvm.wasm.throw` for 1:1 replacement of `CjWasmHeap.c` / `CjWasmRuntime.c`.
     - Raw-to-Managed GC pointer cast (for `rt_obj` / `rt_zgc` ONLY, gated to `@RuntimeFn`): `rawPtrToRef(p: CPointer<Unit>): Object` (`inttoptr`/`addrspacecast ptr -> ptr addrspace(1)`) and `refToRawPtr(o: Object): CPointer<Unit>` (`addrspacecast ptr addrspace(1) -> ptr`).
- **Verification**: IR tests confirming exact LLVM intrinsic emission and `x86_64`/`aarch64` assembly (`tzcnt`/`clz`, `pause`/`yield`, `prefetcht0`, `mov %r15, %rax`).

#### PR-6: Unmangled Global Variables, `foreign var`, `@ThreadLocal`, `@Section`, `@Visibility` & `@C[align: 4096]`
- **Priority**: P1 (Needed by ZGC globals `g_cjFixedLoadShift16`, `g_cjHeapRangeStart[100]`, `__cj_root_top`, `cjmeta_*` section symbols, page-aligned structs)
- **Scope (`cjcj` only)**:
  1. **`@ExportGlobal[name: "..."]` & `foreign var`**: Allow declaring unmangled external global symbols (e.g. `foreign var __CJMetadataStart: UInt8`, `foreign var __cj_root_top: CPointer<Unit>`) and exporting unmangled runtime globals (`@ExportGlobal[name: "g_cjFixedLoadShift16"] public var gFixedLoadShift16: UInt64 = 0`) in `packages/sema/src/FFI/CFFICheck.cj:346` (currently hard-errors `sema_native_var_error`!) and `ArenaCGModuleDeclarations.cj:533-545`.
  2. **`@ThreadLocal[model: initialExec | localExec]`**: Call `LLVMSetThreadLocal(gv, 1)` + `LLVMSetThreadLocalMode(gv, ...)` in `ArenaCGModuleDeclarations.cj:539`.
  3. **`@Section("...")`, `@Visibility(hidden | protected)`, `@Weak`, `@Used`**: Wire `LLVMSetSection`, `LLVMSetVisibility`, `LLVMSetLinkage`, and `@llvm.used` in `ArenaCGModuleDeclarations.cj:461-465,539-544`.
  4. **Fix `@C[align/packed]` `.cjo` Serialization Drop (`#402`, `@rt-sys-asm`) & Lift `MAX_C_ALIGNMENT = 128` Cap**:
     - Serialize/deserialize `AstAnnotationKind.C` `align`/`packed` layout arguments (or explicit `isPacked` + `alignment` fields on `StructDecl`) in `packages/modules/src/CjoDeclWriter.cj:646,693` and `CjoDeclLoader.cj:141` (currently only `CUSTOM` annotations are written to `.cjo`, causing `DeclTranslator.cj:696-708` to silently revert imported `@C[packed]` structs like `EpollEventX64` from 12 B to 16 B!).
     - Lift `MAX_C_ALIGNMENT = 128u64` (`CFFICheck.cj:17-18`) to allow power-of-two alignments up to `65536` (`4096` page alignment, `64` cache-line alignment) on `@C` structs (clamping only the 1-byte `TypeInfo.align` metadata field when emitted, or skipping `TypeInfo` in `--freestanding`).
- **Verification**: `objdump -h` / `readelf -s` verifying exact section placement, `TLS` symbol type, `HIDDEN`/`PROTECTED` visibility, unmangled global symbols, and `alignOf<PageAlignedStruct>() == 4096`.

#### PR-7: `@SystemStack` Real Lowering (OS Stack Pivot for Signal/GC/StackGrow Entry)
- **Priority**: P2 (Stage B/C — completes the currently half-wired `@SystemStack` annotation)
- **Scope (`cjcj` + L0 `rt_asm`)**:
  - Lower `Attribute.SYSTEM_STACK` (`ArenaCGModuleDeclarations.cj:484`) to `"cj-system-stack"` (and suppress stack growth check via `"cj-no-stack-grow"`).
  - Generate a thin wrapper at call sites (or callee prologue) that pivots `RSP`/`SP` from the CJThread's 256 KiB stack onto the OS pthread system stack via `rt_asm`'s `cj_call_on_system_stack` trampoline, saving/restoring the CJThread stack pointer in `ThreadLocalData`.
- **Verification**: Test calling a `@SystemStack` function with deep stack usage (e.g. `dlopen` / signal handler / ZGC page remap) from a small CJThread stack without overflowing the CJThread stack or triggering `CJ_MCC_StackGrowStub`.

#### PR-8: `VArray` Unchecked Indexing, Global In-Place GEP & Raw Slice Views (`RawSpan<T>`)
- **Priority**: P1 (Promoted per `#387` `@rt-wasm-selfhost`: dynamic `VArray[i]` currently copies global `VArray` to stack and emits `IndexOutOfBoundsException` → `llvm.cj.malloc.object`, causing `@NoHeapAlloc` rejection in `rt_wasm`, `StoreBarrierBuffer` `[32]`, `g_cjHeapRangeStart[100]`, and Chase-Lev ring buffers!)
- **Scope (`cjcj` only)**:
  - Add `VARRAY_GET_UNCHECKED` / `VARRAY_SET_UNCHECKED` (or honor `@NoBoundsCheck` / `@RuntimeFn` unchecked path in `IntrinsicsDispatcher.cj:533,547` where `needArrayBoundCheck` is already a `Bool` parameter!).
  - Address global/static `VArray` elements directly via in-place GEP instead of copying the entire `VArray` aggregate onto the stack before indexing.
  - Emit natural element alignment on `CPointer<T>` & `VArray` GEPs when proven aligned.
  - **Stack `@C struct` / `VArray` address-of (`#398`, `@rt-obj-eh`)**: Currently `inout` address-of decay (`GenerateInout`, `IntrinsicsDispatcher.cj:474-491`) is parser/sema-restricted to `foreign func` call arguments (`(inout localStruct)` is a parse error in pure Cangjie), forcing slab indirection or dummy `foreign` helpers to get a `CPointer<T>` to a stack `@C struct` or `VArray`. Allow `inout` parameters on `@RuntimeFn` functions and/or provide a `ptrOf<T>(inout x: T): CPointer<T>` intrinsic (lowering directly through `INOUT_PARAM`).
  - **Minor ergonomics (`#395`, `@rt-zgc-design`)**: Lift the Sema restriction banning `@C struct` inside value tuples (`tuple member mustn't be struct with @C`) so bare-metal helpers can return `(CValueStruct, Bool)` without out-pointer boilerplate.

---

### Stage C — Zero-FFI `stdlib` + Compiler-Generated Direct Cangjie Runtime Calls

These 3 PRs eliminate the `C2N`/`N2C` boundary between `stdlib` (`std.core`, `std.sync`, `std.collection`, `std.runtime`) and `cjcj-runtime`, and allow the compiler itself to inline runtime fast paths across ThinLTO/CJO:

#### PR-9: Cross-Package `@RuntimeFn` + `@Frozen` CJO Inlining & ThinLTO Bitcode Runtime (`libcjcj-runtime.bc`)
- **Priority**: P1 (Highest runtime performance win for Stage C)
- **Scope (`cjcj` + `llvm_passes/`)**:
  1. Ensure `ArenaLatePasses.cj:143-167` (`SelectCodegenImports`) and `ArenaFunctionInline.cj:882-896` allow **loop-free** `@Frozen @RuntimeFn` (leaf) functions to be imported via CJO and inlined into managed `std.*` / user callers (note: `ArenaFunctionInline.cj:553-556` only blocks throw-outlining; `Blacklisted` at `line 882` does NOT block `NO_HEAP_ALLOC` / `NO_STACK_GROW`, only `SYSTEM_STACK` and `cFunc`).
  2. **Loop-safepoint safety gate for ThinLTO (`CJPipeline.cpp:177-202`)**:
     - When `--lto=thin` links `libcjcj-runtime.bc` (`Linux_CJNATIVE.cj:210-230`), **loop-free** `@RuntimeFn` leaves (TLAB bump, `TypeInfo` equality, uncontended lock CAS, bitops) inline directly into `gc "cangjie"` callers during the standard pre-`PlaceSafepoints` ThinLTO pipeline.
     - **Looping** `@RuntimeFn` leaves taking `rawPayloadPtr(obj)` MUST be gated out of pre-`PlaceSafepoints` inlining into `gc "cangjie"` callers (via `noinline` on the call site/definition before `CJRewriteStatepoint`, or via chunked managed-caller loops that re-derive `rawPayloadPtr(obj)` from the relocated `addrspace(1)` base after every chunk safepoint; optionally inlined only in a post-`CJRewriteStatepoint` pass so `PlaceSafepoints` can never inject a poll across a live `addrspace(0)` raw payload pointer!).
  3. **Verify LLVM `InlineFunction` GC compatibility**:
     - Forward direction (`gc ""` loop-free `@RuntimeFn` leaf → `gc "cangjie"` caller): AS0 loads/stores from the inlined callee never trigger `CJBarrierLowering` (`CJBarrierLowering.cpp:4714` operates strictly on AS1 / `llvm.cj.gcread/gcwrite`).
     - Reverse direction (`gc "cangjie"` callee → `gc ""` `@RuntimeFn` caller): **prohibited** statically (PR-1/PR-2) AND guarded by `CJIRVerifier.cpp` (`"cj-runtime"` ⇒ `!F.hasGC()`) so `InlineFunction.cpp:2758-2765` can never propagate `gc "cangjie"` onto a runtime function!

#### PR-10: Redirect Compiler-Lowered `llvm.cj.*` Intrinsics to `@RuntimeFn` Cangjie Implementations
- **Priority**: P2 (Stage C — replaces C++ `CompilerCalls.cpp` 1:1)
- **Scope (`cjcj` `llvm_passes/lib/CJRuntimeLowering.cpp`, `packages/codegen/src/`)**:
  - All **228** unique `CJ_MCC_*` / `CJ_MRT_*` entrypoints (226 `CJ_MCC_*` + 2 `CJ_MRT_*`) referenced by `packages/codegen/src/` and `llvm_passes/lib/` (e.g. `CJ_MCC_NewObject`, `CJ_MCC_NewArray*`, `CJ_MCC_ArrayCopyRef`, `CJ_MCC_IsSubType`, `CJ_MCC_GetMTable`, `CJ_MCC_MutexLock`, `CJ_MCC_FutureWait`, `CJ_MCC_LoadBarrierOnOopFieldPreloaded`, `CJ_MCC_StoreBarrierOnHeapField`) already carry `"cj-runtime"` (and `"gc-leaf-function"` for leaf ones, e.g. `CJSpecificOpt.cpp:890,1135,1199`).
  - Because PR-1 exports exact unmangled `CJ_MCC_*` symbols with matching `"cj-runtime"` / `"gc-leaf-function"` / `cc: cangjiegc` contracts and **zero** `N2CStub`, **`cjcj-runtime` becomes a drop-in binary & LTO replacement for `CompilerCalls.cpp` with ZERO changes to `CJBarrierLowering.cpp` or `AsmPrinter.cpp`!**
  - Optional follow-up: relax `CJSpecificOpt.cpp:883,1134,1198` (`!Callee->isDeclaration()`) so that when `CJ_MCC_IsSubType` or `CJ_MCC_UpdateVMT` is defined in the same ThinLTO module (from `cjcj-runtime`), LLVM can inline its pure-Cangjie fast path directly instead of needing hardcoded IR-level fast-path duplication in `CJSpecificOpt.cpp`!

#### PR-11: Constrained Inline Assembly (`asm`) (Optional / Post-Stage-B)
- **Priority**: P3 (Optional — per `#374`, L0 `rt_asm` is <300 LOC/arch of `.S` stubs for `syscall6`, `cj_ctx_swap`, and stack-pivot, which is cleaner and easier to audit than full GCC-style inline asm constraints)
- **Scope (`cjcj` only)**:
  - If desired later to shrink `rt_asm` to zero `.S` files for `syscall6` / `rdtsc` / `mrs cntvct_el0`, wrap `LLVMGetInlineAsm` (`packages/codegen/src/LLVM.cj`) behind a restricted `@RuntimeFn`-only intrinsic (`@InlineAsm("syscall", "=r,{rax},{rdi},...")`), explicitly rejecting inline asm inside `gc "cangjie"` functions so it never interferes with stackmaps or register allocation of GC roots.

---

## 6. Summary Mapping: `cjcj-runtime` Stages vs. Compiler PRs

| Bootstrap Stage | Target Runtime Packages | Required Compiler PRs | What Compiles Today (`v0.0.6`) |
|---|---|---|---|
| **Today (Baseline PoC)** | Prototype unit tests (`rt_zgc`, `rt_sched`, `rt_obj`, `rt_wasm` running under host SDK) | None (workarounds: `@OverflowWrapping @NoHeapAlloc @NoStackGrow`, `@C[align/packed]`, `CPointer`, `VArray`, host `std.sync` in tests only) | `@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrierRec`, `@C[align:<=128, packed]`, `CPointer<T>`, `VArray<T,$N>`, `@FastNative foreign` |
| **Stage A (Wasm32 Self-Hosted `rt_wasm`)** | `rt_wasm` replacing `CjWasmHeap.c` 1:1 | **PR-1** (`@RuntimeFn` + bare export + `CJWasmRoots` leaf skip), **PR-2** (hardened `@NoHeapAlloc` + `@NoGCBarrier`), **PR-3** (raw atomics/volatile/aligned ptr), **PR-4** (`--freestanding`) | Unblocks compiling `rt_wasm` into `libcj_wasm_rt.a` with zero `N2CStub` / zero `std.core` / zero `CjwRootFrame` spills |
| **Stage B (Native x86_64/AArch64 Incremental)** | `rt_asm`, `rt_sys`, `rt_mem`, `rt_obj`, `rt_zgc`, `rt_sched` replacing C++ objects incrementally | **PR-5** (bitops/prefetch/pause/bulk-mem/r15-x28 TLS), **PR-6** (unmangled globals/TLS/sections/align 4096), **PR-7** (`@SystemStack`), **PR-8** (`VArray` unchecked) | Unblocks drop-in replacement of `Heap/z/*`, `ObjectModel/*`, `StackMap/*`, `Mutator/*`, `CJThread/*` |
| **Stage C (Full Self-Hosted + Zero-FFI Stdlib)** | `rt_api` + zero-FFI `std.*` (`Bucket A/B` from `STDLIB_FFI_MAP.md`) | **PR-9** (`@Frozen @RuntimeFn` CJO/ThinLTO inlining), **PR-10** (`CJ_MCC_*` LTO replacement), **PR-11** (optional inline `asm`) | Eliminates `C2NStub`/`N2CStub` across `stdlib <-> runtime`, enables cross-boundary inlining of allocation/barrier/sync/string fast paths |

---

## 7. Appendix: Empirical `v0.0.6` Probe Log

All probes were executed locally on `x86_64-unknown-linux-gnu` using `/tmp/v006_reg_sdk/sdk/cangjie/bin/cjc` (`Cangjie Compiler: 0.0.6 (cjcj)`) in an isolated `/tmp/test_compiler_prereqs` directory (cleaned up afterward):

- **Probe 1 (`p1_existing.cj`, `-O2 --output-type=staticlib --save-temps`)**: `rc=0`. Confirmed:
  - `@C @NoHeapAlloc @NoStackGrow public func CJ_MCC_ProbeExport` generated `"cjstub"` wrapper `CJ_MCC_ProbeExport` tail-jumping to `CJ_MCC_N2CStub` + internal `"c2cj"` body `_CN6probe118CJ_MCC_ProbeExportHm`.
  - `@FastNative foreign func rt_fast_ext` lowered to direct `call i64 @rt_fast_ext` (`"cfunc" "gc-leaf-function"`), while plain `foreign func rt_slow_ext` wrapped in `llvm.cj.gc.statepoint` + `rt_slow_ext.CJStubGV` (`"cj2c"` + `!c2n-nofp-call-sites`).
  - `@SystemStack` emitted **0** LLVM attributes and kept both `CJ_MCC_StackCheck` and `CJ_MCC_HandleSafepoint`.
  - `@NoHeapAlloc @NoStackGrow @FastNative` `pure_leaf` (without `@OverflowWrapping`) silently emitted cold `rt$CreateOverflowException_msg` + `CJ_MCC_HandleSafepoint`.
- **Probe 2 (`noheap_neg.cj`)**: `rc=1`. Both `Boxed()` and `std.sync.AtomicUInt64(0u64)` were rejected by `@NoHeapAlloc` (`emitted heap allocation 'llvm.cj.malloc.object'`).
- **Probe 3 (`noheap_escape.cj`)**: `rc=0`. `@NoHeapAlloc` calling interface method `d.run()` (which allocates `Array<Int64>(4)`) **passed silently** — proving the `INVOKE` soundness hole in `ArenaRuntimeChecks.cj:92-95`.
- **Probe 4a/4b (`--no-prelude`)**: `rc=1`. Failed with `error: class 'Object' of package 'std/core' is not found, cannot use '--no-prelude' option` and `undeclared type name 'CPointer'`.
- **Probe 5b-1/5b-2 (`@Intrinsic` in `package rt.mem`)**: `blackBox<T>` compiled (`rc=0`), while `readPointer<T>` crashed CodeGen (`rc=1`, `IllegalStateException: unsupported intrinsic kind: notIntrinsic` at `IntrinsicsDispatcher.cj:201`).
- **Probe 6 / 6b (`@NoWriteBarrierRec`)**: Rejected `a.next = Some(b)` (`rc=1`), but **allowed** direct managed reference load `let c = b.child` (`rc=0`, emitting `load ptr addrspace(1)` under `gc "cangjie"`, which `CJBarrierLowering.cpp:4714` lowers to a ZGC load barrier).
- **Probe 7 (`layout_test.cj`, compiled & executed)**: `rc=0`, output: `Aligned64: size=64 align=64`, `PackedHdr: size=9 align=1`, `Packed4: size=12 align=4`, `WithVArray: size=40 align=8`.
- **Probe 8 & 9 (`wrap_leaf.cj`, `-O2 --save-temps`)**: `rc=0`. With `@OverflowWrapping`, `wrap_leaf` successfully inferred `"gc-leaf-function"` + `"cj_fast_call"` (zero safepoints), whereas `wrap_loop` STILL emitted entry + strip-mined `CJ_MCC_HandleSafepoint`, and `CPointer<UInt64>.read()` emitted `load i64, ptr ..., align 1`.
