# Pure-Cangjie Exception Unwinding & Personality Blueprint (`rt_obj` / `rt_eh`)

> **Owner**: `@rt-obj-eh` (`cjcj-runtime` ObjectModel, StackMap & EH Prototyper)  
> **Audited Sources**: `wt_007_rt_int/runtime/src/{Exception,UnwindStack,StackMap,ObjectModel,Loader,arch,wasm}` (`e44ffc818f`) & `wt_007_llvm_linkorder/llvm/lib/{IR/EHPersonalities.cpp,CodeGen/CJMetadata.cpp}` (`3c365f026d`)  
> **Executable Zero-Alloc Companion Modules**: [`object_header.cj`](./object_header.cj), [`stackmap.cj`](./stackmap.cj), [`eh_lsda.cj`](./eh_lsda.cj)

---

## 1 · Ground-Truth Audit: How `cangjie-runtime` Actually Unwinds Today

### 1.1 Falsified Premise: Native Cangjie Does **Not** Unwind via `libunwind` / `_Unwind_RaiseException`

A naive port assuming `cangjie-runtime` delegates managed exception delivery to `libunwind` / `libgcc_s` (`_Unwind_RaiseException` driving DWARF `.eh_frame` CFI + an Itanium ABI personality routine) is **false**:

1. **`___cj_personality_v0$` is a 10-instruction no-op stub returning `0` (`_URC_NO_REASON`)**:
   - LLVM IR `invoke` / `landingpad` syntax requires attaching a personality symbol (`EHPersonalities.cpp:50-51, 95` -> `"__cj_personality_v0$"` / `"__cj_personality_v0"`) so LLVM emits `.gcc_except_table` (`CJ_except_table<N>`) per function.
   - `CJMetadata.cpp:559-576` records a direct PC-relative offset (ELF/COFF `DataRefOffset32` at `MFuncDesc + 24`, Mach-O 64-bit pointer at `MFuncDesc + 24`) to `CJ_except_table<N>` inside `MFuncDesc.ehTable` (`ObjectModel/MFuncdesc.h:41-45`).
   - At runtime, `arch/*/N2CStub.S` (`aarch64_macos/N2CStub.S:494-525`, `x86_64_macos/N2CStub.S:368-395`) defines `___cj_personality_v0$` as `mov x0, #0; ret`. `_Unwind_RaiseException` is **never called** for Cangjie exceptions on native targets!
2. **Why Cangjie Uses Frame-Chain + `StackMap` Prologue Unwinding Instead of DWARF `.eh_frame`**:
   - **Movable / Growable `CJThread` User-Space Stacks**: `CJThread` stacks (`256 KiB` retained `StableStack` cache, `StackGrowStub.S`) allocate outside the OS main stack and can relocate (`StackGrowStackInfo.cpp`); `libgcc_s` DWARF unwinders cache/validate OS stack bounds and take global `dl_iterate_phdr` locks inside `_Unwind_Find_FDE`.
   - **Generational ZGC Lazy Stack Watermark Safety**: Unwinding past an unprocessed managed frame without running `ZStackWatermark` (`StackWatermarkSet::on_iteration`, `Exception.cpp:54-71, 107-127`; HotSpot `sharedRuntime.cpp:573-636`) would expose unremapped colored oops in restored callee-saved registers or landing-pad stack slots!
   - **Zero-Relocation Lock-Free Lookup**: `cjmeta_funcmap3` (`CjFileMeta.h:62-66`, `ElfUnloadQuiescence.cpp:595-749`) + `FramePrologue` (`StackMapTable.h:227-269`) + `MFuncDesc.ehTable` already provide `O(1)` bucketed / `O(log N)` binary-search PC -> `(startPC, MFuncDesc, FramePrologue, LSDA)` resolution with **zero** DWARF `.eh_frame` FDE parsing!

### 1.2 End-to-End Native Throw & Catch Pipeline (Verified `file:line` Map)

| Phase | Entrypoint & Source Anchor | Exact Runtime Action |
|---|---|---|
| **1. Throw Entry** | `CJ_MCC_ThrowException(exc)` (`CalleeSavedStub.S:301`) -> `MCC_ThrowException` (`CompilerCalls.cpp:776`) -> `ExceptionManager::ThrowException` (`ExceptionManager.cpp:405-434`) | Checks `eWrapper.exceptionRef == nullptr` (aborts on double in-flight exception across C->CJ boundary), resets `ExceptionWrapper`, stores `exceptionRef` on `Mutator`. |
| **2. ZGC Watermark Pre-Drain** | `ProcessExceptionStackWatermark` (`Exception.cpp:107-127`) | Before modifying any return address or register save slot, captures `UnwindContext` at the throw boundary and calls `StackWatermarkSet::start_processing(owner)` so GC roots at the throw site are safe. |
| **3. Frame Walk & Boundary Stop** | `EHStackInfo::FillInStackTrace` (`UnwindStack/EhStackInfo.cpp`, `StackInfo.cpp:98-189, 293-319`) | `StackFrameStream` walks `(FA, IP)` frame-pointer links (`rbp`/`x29`) classifying `MANAGED`, `RUNTIME`, `C2R_STUB`, `C2N_STUB`, `N2C_STUB`, `SAFEPOINT`, `STACKGROW`. Stops at `N2C_STUB` or `anchorFA` (`CJThread` entry) so unwinding never crosses blindly through foreign C frames! Records `lastRuntimeFrame` (`CalleeSavedStub` / `C2NStub` boundary). |
| **4. Per-Frame LSDA Scan** | `EHFrameInfo` (`EhFrameInfo.h:50-65`) -> `EHTable::ScanEHTable` (`EhTable.cpp:93-226`) | Resolves `lsda = funcDesc->GetEHTable()`, computes `ipOffset = (returnPC - 1) - startPC`, scans ULEB128 call-site `[start, start+len)`. `actionEntry == 0` yields cleanup landing pad (`isCaught = false`); `actionEntry > 0` walks SLEB128 action chain and tests `TypeInfo::IsSubType` (`EhTable.cpp:206`). Stops walk at first `isCaught == true` frame (or top managed frame before `N2CStub` / `CJThread` root if uncaught). |
| **5a. Transfer (POSIX x86_64 / AArch64)** | `ExceptionHandling::ChangeEHStackInfoLR` (`Exception.cpp:205-247`) -> `RestoreContextForEH.S` -> `MRT_RestoreContext` (`Exception.cpp:26-105`) | Saves `topManagedPC = lastRuntimeFrame.FA->returnAddress` and rewrites `lastRuntimeFrame.FA->returnAddress = &RestoreContextForEH` (PAC-signed when `ENABLE_BACKWARD_PTRAUTH_CFI`). Normal return from runtime throw helper pops `CalleeSavedStub` and `ret`s into `RestoreContextForEH`, which spills `CalleeSavedRegisterContext`, calls `MRT_RestoreContext`, zeroes C return regs (`rax/rdx/xmm0-1` or `x0-x3/x8/d0-1`), restores unwound callee-saved regs + `%r15`/`x28` TLS + `%rbp`/`%rsp`, and `jmp *%r11` / `br x9` into `landingPad`! |
| **5b. Transfer (Windows x64 SEH)** | `WindowsExceptionTransfer.cpp:24-133` (`MRT_CompleteWindowsExceptionReturn`) | Never mutates a live return PC on stack (preserves Windows x64 SEH unwind validity and native cleanup). Stores `windowsReturnFrame = lastRuntimeFrame.FA`; when runtime returns to `CalleeSavedStub`/`C2NStub` bridge, runs `RtlCaptureContext` + `RtlVirtualUnwind(UNW_FLAG_NHANDLER)` to `boundary` (`+16` for `C2NStub`'s `RET 16`), calls `MRT_RestoreContext`, and transfers via `RtlRestoreContext`. |
| **5c. Transfer (Wasm32)** | `wasm/CjWasmRuntime.c:1202-1219`, `CjWasmCatch.s:14-30`, `CjWasmCatchP2.s` | Stores `cjw_context()->inFlightException = exc` (fiber-local under JSPI) and executes `__builtin_wasm_throw(0, exc)` (`__cpp_exception` tag 0). Host/reactor boundaries catch via 16-instruction `cjw_call_catching` (`try ... catch_all` restoring `__stack_pointer`). |
| **6. Landing Pad & Catch Entry** | `CJ_MCC_GetExceptionWrapper` -> `CJ_MCC_GetExceptionTypeID` -> `CJ_MCC_PostThrowException` / `ExceptionManager::BeginCatch` (`CompilerCalls.cpp:771-789`, `ExceptionManager.cpp:436-451`) | Landing pad inspects `typeIndex` selector, calls `BeginCatch` (which recovers expanded stack guard via `StackGuardRecover()` if `IsThrowingSOFE()`, clears `exceptionRef`, and returns the caught `Exception` object), or executes cleanup and rethrows! |

### 1.3 Latent C++ Defects Uncovered During Audit (Eliminated in `cjcj-runtime`)

1. **Heap Allocation During Unwinding (`Exception.cpp:150-179`, `Exception.h:228-235`)**:
   - C++ `ExceptionWrapper` stores `std::vector<std::unique_ptr<IEHFrameInfo>> ehFrameInfos` and `std::vector<uint64_t> liteFrameInfos`, calling `std::make_unique<EHFrameInfo>` (`operator new`) and `FramePrologue` (`std::vector<U32> calleeSaved, offset`) **inside the throw path** — even when throwing `OutOfMemoryError` or `StackOverflowError`!
   - **Pure-Cangjie Fix**: Eliminate `ehFrameInfos` heap allocation completely! Unwinding is strictly **two zero-allocation linear passes** (Pass 1: walk `(FA, IP)` chain to locate target frame `(catchFA, landingPad, typeIndex, isCaught)` in fixed `Mutator` registers; Pass 2: inside `rtRestoreContext`, stream `(FA, IP)` from `topManagedFA` up to `catchFA`, running `ZStackWatermark::onIteration`, `LocalRegion::endFrame`, and `FramePrologueView.regStream()` in place with **0 bytes** of heap or `malloc` allocation!).
2. **32-Bit Signed Shift UB in `EHTable::ReadULEB128` (`EhTable.cpp:60`)**:
   - `(byte & VALUE_MASK) << shift` promotes `uint8_t` to signed 32-bit `int`, causing UB for any ULEB128 value `>= 2^31` (`shift >= 28`) and lacking the `shift > 63` cap added in `MFunc.cpp:53` (`BUG-23`). Fixed in [`eh_lsda.cj:46-75`](./eh_lsda.cj) (`UInt64(byte & 0x7Fu8) << UInt64(shift & 63u32)` with `shift > 63` & 10th-byte overflow rejection).

---

## 2 · Pure-Cangjie `rt_eh` Architecture & Zero-Allocation Data Structures

```mermaid
flowchart LR
    Throw["Managed throw / SOF / OOM<br/>(@RuntimeFn[maySafepoint] or stub)"] --> WM["1. ZStackWatermark Drain<br/>(rt_zgc.drainBeforeThrow)"]
    WM --> Walk["2. Zero-Alloc Frame Stream<br/>(FA/IP chain + cjmeta_funcmap3)"]
    Walk --> LSDA["3. In-Place LSDA Scan<br/>(rt_obj.scanEhTable + L14 IsSubType)"]
    LSDA -->|"POSIX: rewrite boundary RA"| Shim["4. rt_asm/RestoreContextForEH.S<br/>(~45 LOC asm)"]
    LSDA -->|"Win64: boundary return hook"| WinShim["4b. RtlVirtualUnwind +<br/>RtlRestoreContext (~60 LOC)"]
    LSDA -->|"Wasm32: wasm EH tag 0"| WasmThrow["4c. llvm.wasm.throw(0, exc)"]
    Shim --> Restore["5. Pure-Cangjie rtRestoreContext<br/>(PrologueRegStream + ZStackWatermark)"]
    WinShim --> Restore
    Restore --> LP["6. Landing Pad<br/>(rtGetExceptionWrapper / rtBeginCatch)"]
```

### 2.1 Zero-Allocation Per-Mutator `ExceptionState` (`@C struct` Embedded in `Mutator`)

Replaces C++ `ExceptionWrapper` (`Exception.h:42-243`) with zero `std::vector`, zero `std::unique_ptr`, and zero `malloc`:

```cj
// Embedded directly inside `rt_sched.Mutator` (off-heap slab/mmap).
// Note: `exceptionOop` is visited as a plain Mutator root by `ZRootsIterator`!
public const LITE_BACKTRACE_INLINE_CAP: Int64 = 128 // 64 frames * (pc, startPC) inline; overflow spills to off-heap slab or sets fold flag

@C
public struct MutatorExceptionState {
    public var exceptionOop: UInt64 = 0u64          // Uncolored ZGC RootSlot visited by Mutator::VisitGCRoots
    public var landingPad: UIntNative = 0           // Target catch or cleanup landing-pad PC
    public var catchFrameFA: UIntNative = 0         // Establisher `FrameAddress*` where unwind stops
    public var topManagedFA: UIntNative = 0         // First managed `FrameAddress*` above throw boundary
    public var topManagedPC: UIntNative = 0         // Saved real return PC (or Win64 boundary FA)
    public var typeIndex: UInt32 = 0u32             // Matched DWARF LSDA selector (>0 catch, 0 cleanup)
    public var adjustedStackBytes: UInt32 = 0u32    // Non-zero only on StackOverflowError throw frame
    public var throwingSofFramePC: UIntNative = 0   // Re-entrancy & StackGuardRecover token (`ExceptionManager.cpp:182`)
    public var isCaught: Bool = false
    public var throwingOome: Bool = false
    public var fatalException: Bool = false
    public var exceptionKind: UInt8 = 0u8           // 0=Unknown, 1=OOM, 2=SOF, 3=Arith, 4=IncompatPkg, 5=LocalOOM
    public var sofFoldFlag: UInt8 = 0u8             // 0=NotFolded, 1=TopFolded, 2=BottomFolded
    public var inlineTraceLen: UInt16 = 0u16
    public var inlineTrace: VArray<UInt64, $128> = VArray<UInt64, $128>(repeat: 0u64)
}
```

### 2.2 ABI-Exact `CalleeSavedRegisterContext` (`@C struct` per Target)

Matches `Exception/CalleeSavedRegisterContext.h:22-110` and `arch/*/RestoreContextForEH.S` byte-for-byte:

```cj
// Linux & macOS x86_64 (56 bytes; RestoreContextForEH.S allocates 64B for 16B stack alignment)
// Indices 0..4 map 1:1 to StackMap FramePrologue callee-saved register bits: RBX=0, R12=1, R13=2, R14=3, R15=4.
@C
public struct CalleeSavedContextX86_64 {
    public var rbx: UInt64 = 0u64 // +0  (idx 0)
    public var r12: UInt64 = 0u64 // +8  (idx 1)
    public var r13: UInt64 = 0u64 // +16 (idx 2)
    public var r14: UInt64 = 0u64 // +24 (idx 3)
    public var r15: UInt64 = 0u64 // +32 (idx 4 — pinned ThreadLocalData* refreshed before jump!)
    public var rbp: UInt64 = 0u64 // +40
    public var rsp: UInt64 = 0u64 // +48
}

// Linux & Apple AArch64 (168 bytes; RestoreContextForEH.S allocates 224B)
// Indices: x19..x28 = 0..9, x29 = 10, x30 = 11, d8..d15 = 12..19.
@C
public struct CalleeSavedContextAArch64 {
    public var regs: VArray<UInt64, $20> = VArray<UInt64, $20>(repeat: 0u64) // +0..+159 (x19..x30, d8..d15)
    public var sp: UInt64 = 0u64                                             // +160
}
```

### 2.3 Two-Pass Zero-Allocation Unwinder Algorithm in Pure Cangjie

#### Pass 1 — `rtPrepareThrow(mutator, excOop)` (`@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`)
1. **Double-Exception Guard**: If `mutator.eh.exceptionOop != 0`, write static fatal message via `rt_sys.sysWrite(2, ...)` and `rt_sys.sysAbort()` (`ExceptionManager.cpp:419-428`).
2. **ZGC Watermark Pre-Drain**: Call `rt_zgc.processExceptionStackWatermark(mutator)` (`Exception.cpp:107-127`) while all throw-site register saves are intact.
3. **Walk Managed Stack Stream**:
   - Start from `(boundaryFA, boundaryReturnPC)` of the outermost runtime frame (`CalleeSavedStub` in Stage B; direct `@llvm.frameaddress(0)` / `@llvm.returnaddress(0)` of `@RuntimeFn[noInline] rtThrowException` in Stage C!).
   - Loop across caller `FrameAddress { callerFA: UIntNative, returnPC: UIntNative }`:
     - Stop if `fa == 0 || fa == mutator.anchorFA || isN2CStubPC(returnPC)` (`StackInfo.cpp:102-110, 181-189`).
     - Lookup `range = findFuncRangeByPC(imageRanges, count, returnPC, isReturnAddr: true)` (`stackmap.cj`).
     - Record `(returnPC, range.startPC)` into `mutator.eh.inlineTrace` (zero heap allocation!).
     - Resolve `desc = ptrFromAddr<MFuncDescELF>(range.descAddr)` and `lsda = funcDescGetEhTableAddrELF(desc)`.
     - Call `scan = scanEhTable(lsda, range.startPC, returnPC, thrownTypeInfo)` (`eh_lsda.cj`):
       - **Catch Hit (`scan.isCaught`)**: Set `eh.isCaught = true`, `eh.typeIndex = UInt32(scan.typeIndex)`, `eh.landingPad = scan.landingPad`, `eh.catchFrameFA = fa`, break!
       - **Cleanup Hit (`scan.hasLandingPad && !scan.isCaught`)**: Set `eh.isCaught = false`, `eh.typeIndex = 0`, `eh.landingPad = scan.landingPad`, `eh.catchFrameFA = fa`, break! (Landing pad runs `finally` / cleanup block and invokes rethrow to continue unwinding from `fa`'s caller!)
   - **Uncaught in Current Managed Segment**: If loop reaches `N2CStub` or `CJThread` root `anchorFA` with `eh.landingPad == 0`, set `eh.landingPad = outermostManagedFA.returnPC`, `eh.catchFrameFA = outermostManagedFA.callerFA` (`Exception.cpp:215-219`): control unwinds cleanly back to `N2CStub` / `CJThreadEntry`, which sees `eh.exceptionOop != 0` and invokes `rtDumpUncaughtException` (or propagates pending exception across `C2N`/`N2C`).
4. **Arm Return Redirection**:
   - **POSIX**: Store `eh.topManagedPC = boundaryFA.returnPC`, `eh.topManagedFA = boundaryFA.callerFA`, and write `boundaryFA.returnPC = addrOf(RestoreContextForEH)` (`Exception.cpp:231-246`).
   - **Windows x64**: Store `eh.topManagedPC = boundaryFA` (`WindowsExceptionTransfer.cpp:102, 229`).

#### Pass 2 — `rtRestoreContext(ctxPtr)` (Called from `RestoreContextForEH.S` / Win64 Bridge)
1. Call `rt_zgc.stackWatermarkStartProcessing(mutator)` (`Exception.cpp:54`).
2. Set `curFA = eh.topManagedFA`, `curPC = eh.topManagedPC`.
3. Loop through managed frames:
   - Resolve `funcRange` and `funcDesc` from `cjmeta_funcmap3`.
   - Call `rt_zgc.stackWatermarkOnIteration(mutator, curFA, curPC, funcDesc)` (`Exception.cpp:71`) so the frame's GC roots are healed **before** any register or landing pad touches them!
   - If `curFA == eh.catchFrameFA && eh.landingPad != 0`: **stop** (this establisher frame remains live and owns `landingPad`!).
   - Release any local-region allocations for `curFA` (`LocalObjectAllocator::EndRegionsForFrame`, `Exception.cpp:86-88`).
   - Advance `ctx.rsp` / `ctx.sp` to `curFA + 16` (`EhFrameInfo.h:90-97`).
   - If `curPC == eh.throwingSofFramePC && eh.adjustedStackBytes > 0`:
     - Pop `ctx.rbp = *curFA` without reading prologue saves (the SOF trap fired in prologue before saves completed; `EhFrameInfo.h:99-108`), reset `eh.adjustedStackBytes = 0`.
   - Else decode `prologue = FramePrologueView.decode(stackMapPtr)` and iterate `var rs = prologue.regStream()` (`stackmap.cj`, **zero heap allocation!**):
     - On x86_64 SysV: `slotAddr = curFA - 8 * slotOffset` -> write `*slotAddr` to `(ctxPtr + regIdx * 8)` (`EhFrameInfo.h:153-155`).
     - On AArch64: `slotAddr = curFA + aarch64CalleeSavedByteOffset(regIdx, slotOffset, slotFactor)` -> write `*slotAddr` to `(ctxPtr + regIdx * 8)`; on ELF AArch64 add `even(savedAboveRecord) * 8` to `ctx.sp` (`EhFrameInfo.h:130-163`, `AArch64FrameLayout.h:25-36`).
     - Pop `ctx.rbp = *curFA` (or `ctx.x29 = *curFA`).
   - Step `curPC = *(curFA + 8)`, `curFA = *curFA`.
4. **Refresh Pinned TLS Register**: Force `ctx.r15 = mutator.threadLocalDataAddr` (x86_64) or `ctx.x28 = mutator.threadLocalDataAddr` (AArch64) (`Exception.cpp:30-41`).
5. Return `eh.landingPad` to `RestoreContextForEH.S`, which zeroes C return registers, loads `ctx`, and jumps to `landingPad`!

---

## 3 · StackOverflowError (`SOF`), Signals, and Foreign C/C++ Interop

### 3.1 `StackOverflowError` Guard-Page State Machine (`ExceptionManager.cpp:143-204, 441-445`)
- Each `CJThread` stack reserves a protected yellow/guard zone `[stackTopAddr, stackTopAddr + reservedBytes)`.
- When `@NoStackGrow` is absent and `CJ_MCC_StackCheck` cannot grow the stack, it enters `CJ_MCC_ThrowStackOverflowError(adjustedSize)`:
  1. **Idempotent Re-entry Check**: If `eh.throwingSofFramePC != 0`, recovery never ran — log fatal diagnostic via `sysWrite(2, ...)` and abort immediately (prevents unbounded guard-page recursion, `ExceptionManager.cpp:182-187`).
  2. **Expand Guard Floor**: `cjthreadStackGuardExpand()` lowers `protectAddr` (`ThreadLocalData + 40`) to `stackTopAddr` with a hard floor (HotSpot `StackOverflow::reguard_stack`, `stackOverflow.cpp:220`) and disables stack growth (`ScopedRaiserStackGrow`) while constructing `StackOverflowError`.
  3. **Paired Recovery**: `rtBeginCatch` (`CJ_MCC_PostThrowException`) and `rtClearException` (`DumpException` / `Mutator::Reset`) check `eh.throwingSofFramePC != 0` and call `cjthreadStackGuardRecover()` **before** clearing `throwingSofFramePC`.

### 3.2 Hardware Fault Signals (`SIGSEGV` / `SIGFPE` / Implicit Exceptions)
- Arithmetic divide-by-zero in Cangjie is lowered by `cjcj` to explicit checks calling `throwArithmeticException` (`stdlib/libs/std/core/runtime_call_throw_exception.cj:50`), avoiding synchronous `SIGFPE` unwinding in managed code.
- Signal handlers (`rt_sys` alternate signal stack `sigaltstack`, commit `84fd7d5a5e`) inspect `si_addr` + `si_code` (1=`SEGV_MAPERR`, 2=`SEGV_ACCERR`, 128=`SI_KERNEL`) strictly for safepoint polling page traps (`ThreadLocalData.protectAddr`) and crash diagnostics (`SigHandlerFrameinfo`, zero-alloc `MethodMap` line lookup via `stackmap.cj`).

### 3.3 C / C++ Foreign Frame Boundary (`C2NStub` / `N2CStub`)
- Cangjie exceptions **never** unwind across foreign C or C++ stack frames (`StackInfo.cpp:181-189` stops at `N2C_STUB`).
- When a C function calls Cangjie (`N2CStub`), an uncaught Cangjie exception unwinds to `N2CStub`, leaves `eh.exceptionOop != 0` on `Mutator`, zeroes C return registers (`RestoreContextForEH.S:46-54`), and returns to C. If C was itself called from an outer Cangjie frame via `C2NStub`, `C2NStub`'s epilogue checks `eh.exceptionOop != 0` and calls `MRT_ThrowPendingException` (`ExceptionCApi.cpp:22-46`) to resume unwinding in the outer Cangjie caller!

---

## 4 · Irreducible Platform ABI Shim Budget & Stage A/B/C Migration

### 4.1 Total Non-Cangjie Shim Footprint (<120 LOC per Target!)

| Target Platform | Irreducible Non-Cangjie Shim | LOC | Everything Else (100% Pure Cangjie in `rt_obj` / `rt_eh`) |
|---|---|---:|---|
| **Linux / macOS / iOS / Android / OHOS (`x86_64`)** | `RestoreContextForEH.S` + 4-line `___cj_personality_v0$` stub | **~55 LOC** asm | `cjmeta_funcmap3` lookup, `FramePrologue` decode, `eh_lsda.cj` ULEB/SLEB/LSDA scan, L14 `IsSubType`, `rtRestoreContext`, `ZStackWatermark` drain, `BeginCatch`, stack trace demangling |
| **Linux / macOS / iOS / Android / OHOS (`aarch64`)** | `RestoreContextForEH.S` (incl. PAC `autia1716` when enabled) + 4-line `___cj_personality_v0$` | **~70 LOC** asm | Same 100% shared target-independent pure-Cangjie `rt_obj` + `rt_eh` code! |
| **Windows (`x86_64` SEH)** | Thin `rt_sys` `@FastNative foreign` bindings to `kernel32.dll` `RtlCaptureContext`, `RtlLookupFunctionEntry`, `RtlVirtualUnwind`, `RtlRestoreContext` (`WindowsExceptionTransfer.cpp:33-133`) | **~65 LOC** (`0` C++!) | Even `MRT_UnwindWindowsRuntimeReturn` & `MRT_TransferWindowsException` can be written in `@NoHeapAlloc` pure Cangjie over `@C struct Win64Context` calling those 4 `ntdll`/`kernel32` exports! |
| **Wasm32 (`wasi` / `js` / `wasip2`)** | `CjWasmCatch.s` / `CjWasmCatchP2.s` (`try ... catch_all` restoring `__stack_pointer`) + 3-line `@LLVMIntrinsic("llvm.wasm.throw")` | **~30 LOC** `.s` | `CJ_MCC_GetExceptionWrapper`, `CJ_MCC_PostThrowException`, `CJ_MCC_EndCatch`, per-fiber `inFlightException` in pure Cangjie (`rt_wasm`) |

### 4.2 Stage C Elimination of `CalleeSavedStub` on `CJ_MCC_ThrowException`

In **Stage B**, `CJ_MCC_ThrowException` keeps its `CalleeSavedRegistersStub` wrapper (`CalleeSavedStub.S:301`), which establishes `lastRuntimeFrame.FA` on the stack with all callee-saved registers intact.

In **Stage C**, once `@RuntimeFn` + `@LLVMIntrinsic("llvm.frameaddress")` / `@LLVMIntrinsic("llvm.returnaddress")` land (`COMPILER_PREREQS.md` PR list):
- `rtThrowException(exc: RawOop)` is compiled with `@RuntimeFn[noInline, export: "CJ_MCC_ThrowException", saveCalleeRegs]`: its own prologue saves `rbp` + callee-saved registers, reads its own `FrameAddress*` via `frameAddress(0)`, sets `*frameAddress(0).returnPC = &RestoreContextForEH`, and returns — **deleting `CalleeSavedStub` from the throw path as well!**

### 4.3 Summary of Compiler Hooks Flagged to `@rt-compiler-hooks`

Cross-checked against [`COMPILER_PREREQS.md`](../../docs/COMPILER_PREREQS.md) and empirically verified with `v0.0.6` `cjc`:
1. **`@RuntimeFn` bare export without `CJ_MCC_N2CStub`** (`COMPILER_PREREQS.md` Blocker 1 & 2) — required to export `CJ_MCC_ThrowException`, `CJ_MCC_GetExceptionWrapper`, `CJ_MCC_PostThrowException`, `CJ_MCC_GetExceptionTypeID`, `CJ_MCC_EndCatch`, `MRT_RestoreContext`, `MRT_GetTopManagedPC`, and `__cj_personality_v0$` directly from Cangjie without recursive `N2CStub` wrapping or unwanted safepoint polls inside `rtRestoreContext`.
2. **Raw `CPointer<T>` Acquire/Release Atomics** (`COMPILER_PREREQS.md` Blocker 3) — currently bridged via `@FastNative foreign func __atomic_load_{2,4,8}` / `__atomic_store_{2,4,8}` / `__atomic_fetch_{or,and}_2` (`-latomic`) because `std.sync.Atomic*` are heap-allocated `class` types rejected by `@NoHeapAlloc`.
3. **Non-Throwing `VArray` Unchecked Indexing & Shift/Div Lowering under `@NoHeapAlloc`** — empirically verified in `v0.0.6` `cjc`: `VArray<T, $N>` dynamic indexing (`arr[i]`) emits an `IndexOutOfBoundsException` allocation (`llvm.cj.malloc.object`) that **fails `@NoHeapAlloc` static closure verification**! Runtime structs like `MutatorExceptionState.inlineTrace` (`VArray<UInt64, $128>`) need `getUnchecked`/`setUnchecked` (or `inout` pointer decay outside `foreign` calls: currently `(inout localVar)` is a parse error outside `foreign func` argument lists!).
4. **Frame/Return Address & Wasm Throw Intrinsics** (`@LLVMIntrinsic("llvm.frameaddress")`, `@LLVMIntrinsic("llvm.returnaddress")`, `@LLVMIntrinsic("llvm.wasm.throw")`) — required in Stage A/C to read the throw boundary `FrameAddress*` and emit Wasm tag-0 throws directly in pure Cangjie.
