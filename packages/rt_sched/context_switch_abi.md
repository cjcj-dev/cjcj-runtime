# `cjcj-runtime` Layer 0 ↔ Layer 3 Context-Switch Assembly ABI (`context_switch_abi.md`)

> **Owner**: `rt-sched-design` (`packages/rt_sched/cjthread.cj` ↔ `packages/rt_asm/cjthread_context.S`)  
> **Ground-Truth Baselines**:
> - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/cjthread.h:138-202`
> - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/include/inner/gas/offset_macro.h:11-34`
> - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/src/gas/x86/x86_64/cjthread_context.S:23-441`
> - `wt_007_rt_int/runtime/src/CJThread/src/runtime/schedule/src/gas/arm/arm64/cjthread_context.S:24-302`
> - `wt_007_rt_int/runtime/src/Mutator/ThreadLocal.h:30-99`
> - `wt_007_llvm_linkorder/llvm/include/llvm/CodeGen/CangjieRuntimeLayout.h:7-9`

---

## 1 · Why ~100 Lines of Assembly Remain Irreducible

M:N `CJThread` context switching pivots the hardware stack pointer (`%rsp` / `sp`), frame pointer (`%rbp` / `x29`), callee-saved register file, FP control state (`MXCSR` + x87 `FPU_CW` / `FPCR`), and resumes execution via an indirect jump (`jmp *%r11` / `br x3`) without pushing a return address onto the suspended stack. No high-level language function prologue/epilogue can overwrite its own active `%rsp` and jump directly into a mid-frame resumption PC.

Everything **above** these five leaf routines—task allocation, L17 256 KiB `StableStack` management, Chase-Lev work stealing (`work_deque.cj`), `ProcessorCarrierCache`, ZGC `HandshakeState` transitions (`handshake.cj`), netpoll, timers, and synchronization (`CJFuture`/`CJMutex`/`CJMonitor`)—lives in 100% `@NoHeapAlloc @NoStackGrow` pure Cangjie.

---

## 2 · Irreducible 6-Function Symbol Surface (`@FastNative foreign func`)

All routines are marked `@FastNative` (`gc-leaf-function`): **zero `C2NStub`, zero saferegion wrapper**.

| Symbol (ELF / PE; Mach-O prefixes `_CJ_`) | Signature (`cjthread.cj`) | Caller Context | Action |
|---|---|---|---|
| `CJThreadMcall` | `(fn: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>) -> Unit` | Running user `CJThread` (e.g. `CJThreadPark`, `CJThreadResched`) | Saves caller context into `(*gCJThread)->context`, executes `CJThreadRebind(cur, thread->cjthread0, thread, gCJThread)`, resets `%rsp`/`sp` to `cjthread0`, tail-jumps to `fn(cur)` (`%rdi`/`%rcx`/`x0 = cur`). |
| `CJThreadMcallNosave` | `(fn: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>) -> Unit` | Exiting user `CJThread` (`CJThreadExit`) | Identical to `CJThreadMcall` without `ContextSave` (exiting stack is dead). |
| `CJThreadExecute` | `(nextCJThread: CPointer<Unit>, gCJThread: CPointer<CPointer<Unit>>) -> Unit` | Scheduler `cjthread0` (`ProcessorSchedule`) | Executes `CJThreadRebind(cjthread0, nextCJThread, thread, gCJThread)`, restores `nextCJThread->context`, tail-jumps to saved `rip`/`pc`. |
| `CJThreadContextInit` | `(ctx: CPointer<Unit>, fn: CPointer<Unit>, stackBase: CPointer<UInt8>) -> Unit` | Any thread (`CJThreadMake` / `CJThread0Make`) | Initializes `ctx.rip/pc = fn`, target-aligned `ctx.rsp/sp`, and default FP control words (`stmxcsr`+`fstcw` / `mrs fpcr`). |
| `CJThreadContextGet` | `(ctx: CPointer<Unit>) -> Unit` | OS carrier entry (`ThreadEntry`) | Captures current context into `ctx` and returns (`ret`). |
| `CJThreadContextSet` | `(ctx: CPointer<Unit>) -> Unit` | Non-default scheduler exit | Unconditionally restores `ctx` and jumps to `ctx.rip/pc`. |

---

## 3 · Mandatory Binary Offset Contracts

### 3.1 Control-Block & Carrier Offsets (`offset_macro.h:12-21`, `CangjieRuntimeLayout.h:7-9`)

| Structure | Field | 64-bit Offset | Consumers |
|---|---|---:|---|
| `CJThreadControlBlock` | `thread` (`CarrierThreadABI*`) | **`0x10` (16)** | `CJThreadRebind` (`cjthread_context.S`) |
| `CJThreadControlBlock` | `context` (`CJThreadContext`) | **`0x18` (24)** | `CJThreadMcall`, `CJThreadExecute` (`cjthread_context.S`) |
| `CJThreadControlBlock` | `id` (`UInt64`) | **`0x150` (336)** SysV x86_64 · **`0x1c8` (456)** AArch64 · **`0x218` (536)** Win64 | LLVM compiled `CJMutex` fast-path owner check (`X86MCInstLower.cpp:3719`, `AArch64AsmPrinter.cpp:2249`) |
| `CarrierThreadABI` (`Thread`) | `cjthread` (`CJThreadControlBlock*`) | **`0x10` (16)** | `CJThreadRebind` (`movq dst, 0x10(thread)`) |
| `CarrierThreadABI` (`Thread`) | `cjthread0` (`CJThreadControlBlock*`) | **`0x18` (24)** | `CJThreadMcall[Nosave]` (`movq 0x18(thread), cjthread0`) |
| `ThreadLocalData` (`%r15` / `x28`) | `buffer` / `mutator` / **`cjthread`** / `schedule` / `preemptFlag` / **`protectAddr`** / **`pollingWord`** / `gcData` | `+0` / `+8` / **`+16`** / `+24` / `+32` / **`+40`** / **`+48`** / `+96` | `gCJThread = &tlData->cjthread` (`tlData + 16`); stack check compares `%rsp`/`sp` against `*(tlData + 40)`; safepoint poll checks `*(tlData + 48)` |

### 3.2 `CJThreadRebind` Four-Store Invariant

Both `CJThreadMcall[Nosave]` (`cur -> cjthread0`) and `CJThreadExecute` (`cjthread0 -> next`) execute these exact four pointer stores atomically with respect to the carrier OS thread:

```text
1. curCJThread->thread   (+0x10) = NULL
2. dstCJThread->thread   (+0x10) = thread
3. thread->cjthread      (+0x10) = dstCJThread
4. *gCJThread     (tlData + 0x10) = dstCJThread
```

### 3.3 `CJThreadContext` Register Layout & Stack Alignment

#### x86_64 (`0x48` B SysV · `0x110` B Win64)
- `+0x00`: `rsp` (saved as `leaq 8(%rsp), %r11` on `call CJThreadMcall` so return slot is popped; initialized by `CJThreadContextInit` to **`stackBaseAddr - 8`** with `*(stackBaseAddr - 8) = 0` on SysV so the entry function's `push %rbp` lands 16-byte aligned! On Win64, initialized to **`stackBaseAddr - 0x28`** for 32-byte home shadow space + 8-byte fake return slot).
- `+0x08`: `rbp` (`0` on fresh stack to terminate DWARF/StackMap unwind!), `+0x10`: `rbx`, `+0x18`: `rip` (saved from `(%rsp)`), `+0x20..+0x38`: `r12..r15`, `+0x40`: `mxcsr` (`u32`), `+0x44`: `fpuCw` (`u16`).
- Win64 appends `+0x48`: `rdi`, `+0x50`: `rsi`, `+0x58..+0xE8`: `xmm6..xmm15`, `+0xF8..+0x108`: TEB `%gs:{0x10, 0x08, 0x1478}` stack bounds.

#### AArch64 (`0xC0` B Linux & Darwin)
- `+0x00..+0x50`: `x18..x28`, `+0x58`: `x29` (FP), `+0x60`: `x30` (LR, `0` on fresh stack and `Context0Reset`!), `+0x68`: `pc` (distinct from `x30` so `CJThreadEntry` prologue `stp x29, x30, [sp, #-N]!` pushes `lr = 0` rather than a self-looping `pc`!), `+0x70`: `sp` (16-byte aligned `stackBaseAddr`), `+0x78..+0xB0`: `d8..d15` (low 64 bits of `v8..v15`), `+0xB8`: `fpcr` (`u32`).
- **Apple Darwin ABI Rule (`arm64/cjthread_context.S:54-59`)**: `ContextResume` MUST load `ldr x19, [ctx, #0x8]` and NEVER overwrite `x18` (reserved by macOS kernel/TLS).

---

## 4 · ZGC `HandshakeState` & `StackWatermark` Park / Dispatch Protocol

To allow concurrent ZGC root scanning and lock-free `tryProcess` handshakes across M:N context switches without stopping carrier threads (`Mutator.cpp:293-360`, `processor.cpp:898-935`):

1. **Before `CJThreadMcall` (Park / Yield)**:
   - Publish top managed frame (`FA`, `IP`) into `Mutator.uwContext` (`PreparedToPark`).
   - Call `handshakeEnterSafe(&mutator.handshakeState)` (`inSafe.store(1, RELEASE)`). Remote handshakers (`handshakeTryProcess`) may now safely process queued operations while the `CJThread` sits in a `WorkStealDeque` or waitqueue.
2. **Before `CJThreadExecute` (Dispatch on `cjthread0`)**:
   - Store `nextCJThread.stack.stackGuard` into `tlData->protectAddr` (`+40`).
   - Rebind `tlData->mutator` (`+8`), `tlData->buffer` (`+0`), and `tlData->gcData` (`+96`).
   - Call `handshakeLeaveSafe(&mutator.handshakeState)` (`inSafe.store(0, SEQ_CST)` + `filterQueueIsEmptySeqCst` Dekker check + `claimLock` barrier if non-empty).
   - Call `updatePollValues(mutator, state, pollRegistry)` -> writes unified 3-state `tlData->pollingWord` (`+48`: `1` if armed or `StackWatermark` unstarted, `lowestWatermark` if active, `~1` if disarmed) and processes any pending self-handshake before jumping into `CJThreadExecute`.
