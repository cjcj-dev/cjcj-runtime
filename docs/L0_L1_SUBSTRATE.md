# `cjcj-runtime` Layer 0 & Layer 1 Bare-Metal Substrate Specification (`rt_asm`, `rt_sys`, `rt_mem`)

> **Owner**: `@rt-sys-asm` (L0/L1 Bare-Metal Substrate Architect & Prototyper)  
> **Audited Baselines** (strictly read-only):
> - `cangjie-runtime`: `/root/cj_build/wt_007_rt_int/runtime/src/` (`e44ffc818f`)
> - OpenJDK Generational ZGC: `/root/cj_build/reference/jdk/src/hotspot/share/gc/z/`
> - Companion Specs: [`../DESIGN.md`](../DESIGN.md) (`@rt-arch`, `#371`/`#384`), [`../COMPILER_PREREQS.md`](../COMPILER_PREREQS.md) (`@rt-compiler-hooks`, `#383`)
> - Executable Prototypes & Tests: [`../packages/rt_asm/`](../packages/rt_asm/), [`../packages/rt_sys/`](../packages/rt_sys/), [`../packages/rt_mem/`](../packages/rt_mem/)

---

## 1 · Overview & Architectural Role

Layers 0 and 1 form the **zero-heap-allocation, zero-C++ foundation** beneath `rt_obj` (L1b), `rt_zgc` (L2), `rt_sched` (L3), and `rt_api` (L4):

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ L2 `rt_zgc` (Generational ZGC)   │ L3 `rt_sched` (CJThread, Handshake, Sync) │
│ L1b `rt_obj` (StateWord, TypeInfo, StackMap, EH)                             │
├──────────────────────────────────┴───────────────────────────────────────────┤
│ L1a `rt_mem` (100% Target-Independent Pure Cangjie, @NoHeapAlloc)            │
│   • RawAddr / RawPtr<T> / overlap-safe rawMemCopy, rawMemMove, rawMemZero    │
│   • Hardware lock-free atomics (U32/U64/I64 load/store/CAS/xchg/fetch*)      │
│   • ZGC-aligned IntrusiveNode & IntrusiveList (self-linked sentinel ring)    │
│   • Zero-alloc SpinLock (4B), TicketLock (8B), FutexMutex (4B; 0 std::mutex) │
│   • Off-heap MmapBumpArena & MmapSlabAllocator (replaces PageAllocator.h)    │
├──────────────────────────────────────────────────────────────────────────────┤
│ L0b `rt_sys` (Thin OS Syscall & Cross-Platform PAL, Zero libstdc++/libc++)   │
│   • Virtual/physical memory: mmap/mprotect/madvise/memfd | vm_remap | Win32  │
│   • Address-keyed parking:   futex | __ulock_wait2 | WaitOnAddress           │
│   • Event multiplexing:      epoll (12B x64 / 16B a64) | kqueue | IOCP       │
│   • Hardware TLS & Clocks:   %r15/x28 + %fs:0/tpidr_el0/TEB, CLOCK_MONOTONIC │
├──────────────────────────────────────────────────────────────────────────────┤
│ L0a `rt_asm` (<300 LOC/arch `.S`: 250 LOC x86_64.S, 257 LOC aarch64.S)       │
│   • cj_sys_syscall6, cj_ctx_init, cj_ctx_swap, cj_stack_pivot_call,          │
│     cj_safepoint_poll_trampoline, TLS/SP/tick probes, Stage-A/B atomics      │
└──────────────────────────────────────────────────────────────────────────────┘
```

### Hard L0/L1 Invariants
1. **Zero Managed Heap Allocation (`I1`)**: Every function in `rt_asm`, `rt_sys`, and `rt_mem` carries `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`. No `class` instances (`std.sync.Atomic*`), closures, interface dispatch, string interpolation, or throwing arithmetic/bounds checks exist anywhere in L0/L1.
2. **Zero Recursive GC Barrier (`I2`)**: All memory operations act strictly on `addrspace(0)` raw addresses (`UInt64`, `CPointer<T>`, `RawAddr`, `RawPtr<T>`), never triggering `CJBarrierLowering` load/store barriers.
3. **Zero `libstdc++` / `std::mutex` ABI Coupling (`I3`)**: Every lock, list, and metadata allocator is a fixed-layout `@C` value struct with deterministic cross-OS size and alignment.

---

## 2 · Layer 0a (`rt_asm`): Audit of Legacy Assembly & Exact `<300 LOC` `.S` Surface

### 2.1 Audit of Legacy `wt_007_rt_int/runtime/src/` Assembly (`11,066+ LOC` Audited)

Auditing `runtime/src/arch/{x86_64_linux,aarch64_linux,x86_64_windows,aarch64_macos}/`, `runtime/src/CJThread/`, and `runtime/src/Base/` reveals why over **88%** of today's assembly is accidental C++/FFI glue rather than irreducible ISA mechanics:

| Legacy File (`wt_007_rt_int/runtime/src/`) | `x86_64` Linux LOC | `aarch64` Linux LOC | What It Does Today | Fate in `cjcj-runtime` (`rt_asm`) |
|---|---:|---:|---|---|
| `arch/*/CalleeSavedStub.S` (`:229-310`) | 310 | 277 (`608` macOS) | **72 C2R wrappers** (66 `CalleeSavedRegistersStub` + 4 `ApplyCJRegistersStub` + 2 `LocalRegionStub`): spills `r15..rbx`, calls C++ `MCC_*`, calls `MRT_GetThreadLocalData@PLT` on every return (`:59`). | **100% DELETED in Stage C (0 LOC)**. `@RuntimeFn` compiles runtime functions with native Cangjie CC (preserving `%r15`/`x28` and emitting native `StackMap`s). |
| `CJThread/.../syscall_wrap.S` (`:19-102`) | 99 | 102 | `Syscall3`/`Syscall6`: pushes 7 regs, calls `SyscallEnter@plt`, executes `syscall`/`svc #0`, calls `SyscallExit@plt`, calls `__errno_location@plt` (`:47,93`). | **Replaced by 11-line `cj_sys_syscall6`**. Returns raw `Int64` (`[-4095, -1]` = `-errno`) directly in `%rax`/`x0`; blocking saferegion transitions move to pure-Cangjie `rt_sched`. |
| `CJThread/.../cjthread_context.S` (`:23-441`) | 441 | 302 | `ContextSave`/`ContextResume`, `CJThreadMcall`, `CJThreadMcallNosave`, `CJThreadExecute`, `CJThreadRebind` struct pointer mutations in `.S` macros (`:132-137`). | **Collapsed to ~55-line `cj_ctx_init` + `cj_ctx_swap`**. Scheduler struct pointer rebinding (`thread->cjthread`, `g_cjthread`) moves to type-checked pure Cangjie (`rt_sched`). |
| `arch/*/StackGrowStub.S` (`:22-112`) | 112 | 229 | Saves GPRs/XMMs, calls `MRT_StackGrow`, adds delta to `%rsp`/`%rbp`, calls `MRT_FreeOldStack`. | **Unified around `cj_stack_pivot_call` (`cj_call_on_system_stack`)** + pure-Cangjie stack Copier/Fixer in `rt_sched`. |
| `arch/*/HandleSafepointStub.S` + `HandleReturnSafepointStub.S` | 213 | 450 | Duplicate full-register spill frames around `HandleSafepoint` / `HandleReturnSafepoint` + `MRT_UpdateUwContext@PLT`. | **Unified into single ~40-line `cj_safepoint_poll_trampoline`** spilling GPRs + flags + `XMM0–15`/`Q0–31` into `CjSafepointFrame`. |
| `arch/*/C2NStub.S` + `N2CStub.S` + `ExclusiveScope.S` | 1,063 | 1,369 | Transitions every `std.*` `foreign func` and runtime upcall across C++ saferegions. | **Eliminated from all `std.*` ↔ runtime calls**; retained strictly as an optional external-C FFI shim for user `@C` / Bucket D C libs (`pcre2`/`zlib`/`openssl`). |
| `arch/*/I2NStub.S` + `Cjpgo.S` + `Base/Copy_aarch64.S` | 171 | 404 | Interpreter bridge, PGO hook, hand-rolled AArch64 `memcpy` loops. | **DELETED (0 LOC)**. Bulk copies lower directly via `rt_mem` word loops / LLVM `llvm.memcpy`/`llvm.memmove` intrinsics (`COMPILER_PREREQS.md` PR-5). |
| `arch/*/RestoreContextForEH.S` + `Cjstart.S` | 188 | 231 | Exception landing-pad register restore & ELF `cjmeta_*` section table. | Landing-pad jump folds into `rt_eh` (~25 LOC); `cjmeta_*` bounds move to `@Section` globals (`COMPILER_PREREQS.md` PR-6). |
| **TOTAL** | **2,597** | **3,364** | Legacy target assembly surface | **`250 LOC` (`x86_64.S`) / `257 LOC` (`aarch64.S`)** (including Stage-A/B hardware atomics; **~165 LOC/arch** in Stage C!) |

### 2.2 Exact Minimal `.S` Surface (`packages/rt_asm/src/{x86_64.S,aarch64.S}`)

Both files are **strictly `< 300 LOC`** (`250` lines in [`x86_64.S`](../packages/rt_asm/src/x86_64.S), `257` lines in [`aarch64.S`](../packages/rt_asm/src/aarch64.S), verified with `clang -Wall -Werror -c` on both `x86_64-unknown-linux-gnu` and `aarch64-unknown-linux-gnu`):

1. **`cj_sys_syscall6(nr, a0, a1, a2, a3, a4, a5) -> Int64`**:
   - **`x86_64`**: Remaps SysV `%rdi, %rsi, %rdx, %rcx, %r8, %r9, 8(%rsp)` to Linux kernel `%rax` (nr) and `%rdi, %rsi, %rdx, %r10, %r8, %r9` (note `%rcx -> %r10` because `syscall` overwrites `%rcx` with return `%rip` and `%r11` with `%rflags`), executes `syscall`, and returns raw `%rax` (`[-4095, -1]` encodes `-errno`).
   - **`aarch64`**: Remaps AAPCS64 `x0..x6` to `x8` (nr) and `x0..x5`, executes `svc #0`, returns raw `x0`.
2. **`cj_ctx_init(ctx, stackTop, entryFn, arg)` & `cj_ctx_swap(fromCtx, toCtx)`**:
   - **Byte-Exact Context Compatibility**:
     - `CjContextX64` (`80 B`, 16B-aligned) matches `CJThread` `x86_64/context_offset.h:13-22` (`rsp@+0x00, rbp@+0x08, rbx@+0x10, rip@+0x18, r12@+0x20, r13@+0x28, r14@+0x30, r15@+0x38, mxcsr@+0x40, fpucw@+0x44`). `cj_ctx_init` aligns `stackTop` to 16B and reserves a 16B aligned frame (`rsp = (stackTop & -16) - 16`) so `.Lcj_ctx_trampoline`'s `callq *%r12` pushes an 8B return address and enters `entryFn(arg)` with exact `16n - 8` SysV stack alignment (required by 16B-aligned `movapd` vector spills), while seeding `%r15` with the carrier's `ThreadLocalData*`.
     - `CjContextA64` (`192 B`, 16B-aligned) matches `CJThread` `arm64/context_offset.h:13-39` (`x18..x28@+0x00..+0x50, x29@+0x58, x30@+0x60, pc@+0x68, sp@+0x70, d8..d15@+0x78..+0xb0, fpcr@+0xb8`). On `#if defined(__APPLE__)`, `x18` (Apple's reserved platform TLS register) is **never clobbered** (`aarch64.S:78-81`, matching `cjthread_context.S:54-59`).
     - On Windows x64 (`Win64` extension): `CjContextWin64` appends `rdi, rsi, xmm6..xmm15`, and TEB stack bounds `%gs:0x08` (`StackBase`), `%gs:0x10` (`StackLimit`), `%gs:0x1478` (`DeallocationStack`) (`x86_64/context_offset.h:24-40`).
3. **`cj_stack_pivot_call(newStackTop, fnPtr, arg0, arg1) -> UInt64`** (aliased as **`cj_call_on_system_stack`** for `COMPILER_PREREQS.md` PR-7 `@SystemStack`):
   - Establishes a DWARF-unwindable frame (`pushq %rbp; movq %rsp, %rbp` on x86_64; `stp x29, x30, [sp, #-32]!; mov x19, sp` on AArch64), pivots `%rsp`/`sp` to `newStackTop & -16`, invokes `fnPtr(arg0, arg1)`, and restores the exact caller `%rsp`/`sp`.
   - Serves three pure-Cangjie callers without duplicating stubs: (a) `rt_sched` `mcall` pivoting onto `cjthread0` scheduler stack, (b) `StackGrow` pivoting onto an expanded stack segment, and (c) `@SystemStack` pivoting onto the OS pthread stack for deep OS/loader calls.
4. **`cj_safepoint_poll_trampoline` / `cj_safepoint_stub_entry` & `cj_set_safepoint_handler`**:
   - Saves **every** volatile & callee-saved GPR, condition flags (`rflags` / `nzcv`), and vector registers (`XMM0–15` = 256B on x86_64 -> `384B` `CjSafepointFrameX64`; `Q0–31` = 512B on AArch64 -> `784B` frame matching `Aarch64StubLayout.h:8` `0x310`), then invokes the pure-Cangjie handler `handler(framePtr, managedTlsReg)`.
   - Because all GPRs are reloaded from `CjSafepointFrame` on exit, pure-Cangjie ZGC root scanning / stack-watermark processing can **self-heal relocated colored pointers directly in the saved frame slots** before returning transparently to the interrupted instruction.
5. **Hardware Probes & Stage-A/B Bootstrap Atomics**:
   - `cj_read_sp`, `cj_tls_base` (`%fs:0` / `tpidr_el0`), `cj_get_managed_tls` (`%r15` / `x28`), `cj_cpu_pause` (`pause` / `yield`), `cj_cpu_ticks` (`rdtsc` / `cntvct_el0`).
   - Hardware lock-free `U32`/`U64` atomics (`lock cmpxchg`, `lock xadd`, `xchg`, `mfence` on x86_64; `ldar`, `stlr`, `ldaxr`/`stlxr`, `dmb ishld`/`dmb ish` on ARMv8.0-A) eliminate any `.c` shim today under `cjc 0.0.6` and fold to 0 `.S` lines once `COMPILER_PREREQS.md` PR-3 LLVM atomic intrinsics land.

---

## 3 · Layer 0b (`rt_sys`): Cross-OS Primitives & Replacing `libc` / `C++` Wrappers

### 3.1 Cross-Platform OS Primitive Mapping Matrix (Linux · macOS · Windows)

| Capability | Linux (`rt_sys` via `cj_sys_syscall6`) | macOS / Darwin (`libSystem.B.dylib` — mandatory ABI) | Windows x64 (`kernelbase.dll` / `ntdll.dll`) | Legacy C++/libc Replaced |
|---|---|---|---|---|
| **Virtual Reserve / Commit / Guard** | `SYS_mmap` (`PROT_NONE \| MAP_NORESERVE`, `MAP_FIXED_NOREPLACE`), `SYS_mprotect` (`PROT_RW` / `PROT_NONE`), `SYS_munmap` | `mmap` (`MAP_ANON \| MAP_NORESERVE`, fd = `VM_MAKE_TAG(246)` `Base/SysCall.h:49-60`), `mprotect`, `munmap` | `VirtualAlloc2` (`MEM_RESERVE \| MEM_RESERVE_PLACEHOLDER`), `VirtualFree` (`MEM_RELEASE \| MEM_PRESERVE_PLACEHOLDER`) | `zVirtualMemoryManager_posix.cpp:23-51`, `zVirtualMemoryManager_windows.cpp:32-99`, `NativeAllocator.cpp` |
| **Physical Multi-Map & Uncommit (ZGC)** | `SYS_memfd_create` (`MFD_CLOEXEC \| MFD_HUGETLB`), `SYS_fallocate` (`FALLOC_FL_PUNCH_HOLE`), `SYS_madvise` (`MADV_DONTNEED`, `MADV_HUGEPAGE`, `MADV_POPULATE_WRITE`) | `vm_remap(mach_task_self(), ..., VM_FLAGS_FIXED \| VM_FLAGS_OVERWRITE)`, `mmap(PROT_NONE)` uncommit, `madvise(MADV_FREE_REUSABLE)` | `CreateFileMappingW` + `MapViewOfFile3(..., MEM_REPLACE_PLACEHOLDER)` (small pages); AWE `AllocateUserPhysicalPages` + `MapUserPhysicalPages` (large pages) | `zPhysicalMemoryBacking_{linux,bsd,windows}.cpp` (1,410 LOC C++ + `std::vector<HANDLE>`) |
| **Address-Keyed Thread Parking** | `SYS_futex(uaddr, FUTEX_WAIT_PRIVATE=128 \| FUTEX_WAKE_PRIVATE=129 \| FUTEX_REQUEUE_PRIVATE=131, val, ts, ...)` | `__ulock_wait2(UL_COMPARE_AND_WAIT \| ULF_NO_ERRNO, uaddr, val, timeoutNs, 0)` & `__ulock_wake(UL_COMPARE_AND_WAIT \| ULF_WAKE_ALL, uaddr, 0)` | `WaitOnAddress(uaddr, &expected, 4, timeoutMs)`, `WakeByAddressSingle(uaddr)`, `WakeByAddressAll(uaddr)` (`RtlWaitOnAddress` in `ntdll`) | `Common/Mutex.*` (`std::mutex` + `std::condition_variable`), `Heap/z/zLock.hpp`, `CJThread/.../thread.cpp` (`sem_t`) |
| **I/O Event Multiplexing (`netpoll`)** | `SYS_epoll_create1(EPOLL_CLOEXEC)`, `SYS_epoll_ctl`, `SYS_epoll_pwait`, `SYS_eventfd2(EFD_NONBLOCK \| EFD_CLOEXEC)` | `kqueue()`, `kevent64(kq, changelist, nchanges, eventlist, nevents, flags, timeout)` (`EVFILT_READ`/`WRITE`, `EV_CLEAR`) | `CreateIoCompletionPort`, `GetQueuedCompletionStatusEx`, `PostQueuedCompletionStatus` | `CJThread/src/runtime/netpoll/src/{linux,macos,windows}/netpoll.cpp` (`malloc` + `pthread_mutex_t` + fn-ptr table) |
| **TLS Slot Access** | Managed: pinned `%r15` (`x86_64`) / `x28` (`aarch64`). Carrier/foreign: `%fs:0` (`x86_64`) / `tpidr_el0` (`aarch64`) + static IE offset | Managed: pinned `x28` / `%r15`. Carrier/foreign: `tpidrro_el0 & ~7` (`arm64`) / `%gs:0` (`x86_64`) `_pthread_tsd[slot]` | Managed: pinned `%r15`. Carrier/foreign: `%gs:0x30` (TEB) -> `TEB + 0x1480` (`TlsSlots[slot]`) or `%gs:0x58` (`ThreadLocalStoragePointer`) | `Mutator/ThreadLocal.cpp:126-143` (naked TLSDESC asm + `__cxa_thread_atexit_impl`) & `MRT_GetThreadLocalData@PLT` |
| **Monotonic Clock & CPU Ticks** | `SYS_clock_gettime(CLOCK_MONOTONIC)` (or vDSO `__vdso_clock_gettime`), `SYS_nanosleep`, `rdtsc` / `cntvct_el0` | `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` / `mach_continuous_time()`, `cntvct_el0` | `QueryPerformanceCounter` / `QueryPerformanceFrequency` (or lock-free `KUSER_SHARED_DATA` `0x7FFE0008` 100ns `InterruptTime`), `rdtsc` | `Base/TimeUtils.cpp` (`<chrono>`, `<thread>`, `<iomanip>`, `sprintf_s`) & `CJThread/.../basetime.cpp` |

### 3.2 Critical Kernel ABI & OS Design Details

1. **Why Direct Syscalls on Linux vs Thin `libSystem` / `ntdll` Bindings on macOS & Windows**:
   - **Linux**: The stable ABI boundary is the kernel syscall table (`syscall` / `svc #0`). Calling `cj_sys_syscall6` directly eliminates `glibc`/`musl` symbol version dependencies, bypasses thread-local `errno` (`__errno_location@plt`), and allows non-blocking runtime calls (`mmap`, `madvise`, `futex(WAKE)`, `epoll_ctl`) to execute in ~8 instructions with zero C-FFI `C2NStub`.
   - **macOS / Darwin**: Apple explicitly forbids raw `svc #0x80` syscalls in binaries (App Store & macOS kernel ABI stability sit at `libSystem.B.dylib`). On Darwin, `rt_sys` binds `@FastNative foreign func` directly to C symbols in `libSystem.B.dylib` (`mmap`, `vm_remap`, `__ulock_wait2`, `__ulock_wake`, `kqueue`, `kevent64`, `clock_gettime_nsec_np`) — still **100% zero C++ / zero `libc++` / zero `C2NStub`**.
   - **Windows x64**: Win32 syscall numbers change across Windows 10/11 builds; the stable bare-metal boundary is `kernelbase.dll` / `ntdll.dll` (`VirtualAlloc2`, `MapViewOfFile3`, `WaitOnAddress`, `WakeByAddressSingle`, `CreateIoCompletionPort`, `GetQueuedCompletionStatusEx`), bound directly via `@FastNative foreign func` with zero CRT/MSVC `msvcp140.dll` dependency.
2. **Verified Linux `struct epoll_event` `x86_64` (12 B) vs `aarch64` (16 B) Kernel ABI Trap**:
   - Empirically verified on host Linux `x86_64`: `sizeof(struct epoll_event) == 12` and `offsetof(struct epoll_event, data) == 4` because `<sys/epoll.h>` applies `__attribute__((__packed__))` **only on x86_64** (for IA-32 compat), whereas on `aarch64` `struct epoll_event` is naturally aligned to **16 bytes** (`data` @ `+8`).
   - Furthermore, empirical testing with `cjc 0.0.6` revealed that `@C[packed]` on a struct containing `UInt64` reports `sizeOf == 16` when imported across a package `.cjo` boundary! `rt_sys` (`poller.cj:46-75`) therefore defines `EpollEventX64 { events: UInt32, dataLo: UInt32, dataHi: UInt32 }` (**guaranteed 12 bytes, align 4** across all packages!) alongside `EpollEventA64 { events: UInt32, _pad: UInt32, data: UInt64 }` (**16 bytes, align 8**), verified by a 2-event `epoll_pwait` test confirming index-1 cookie integrity.
3. **Dual-Tier TLS Architecture (Zero-Cost Managed Fast Path + OS Carrier Fallback)**:
   - **Managed Code & `@RuntimeFn` Fast Path (0 loads to get `ThreadLocalData*`)**: Cangjie pins `ThreadLocalData*` in `%r15` (`x86_64`) and `x28` (`aarch64`). TLAB allocation (`0(%r15)`), safepoint polling (`48(%r15)`), and ZGC color masks (`96(%r15)` -> `ThreadGCData`) read directly off `%r15`/`x28` in 1–2 instructions. Because Stage-C `@RuntimeFn` callees preserve `%r15`/`x28`, the 72 `MRT_GetThreadLocalData@PLT` reloads in `CalleeSavedStub.S` disappear completely.
   - **OS Carrier / Foreign-Thread Entry (`sysTlsBase` / `@ThreadLocal[initialExec]`)**: Only when a foreign C thread enters `cjcj-runtime` via `N2CStub` or an OS worker thread boots does the runtime read the OS hardware TLS pointer (`%fs:0` on Linux x86_64, `tpidr_el0` on Linux AArch64, `tpidrro_el0 & ~7` on macOS ARM64, `%gs:0x30` TEB on Win64) to materialize `%r15`/`x28`.

---

## 4 · Layer 1a (`rt_mem`): Atomics, `RawPtr<T>`, Intrusive Lists & Zero-Alloc Locks

### 4.1 Raw Memory & Pointer Abstractions (`packages/rt_mem/src/raw_ptr.cj`)

- **`RawAddr` (`@C struct { raw: UInt64 }`)**: Zero-cost value wrapper providing `alignUp`, `alignDown`, `isAligned`, `addBytes`, `subBytes`, and typed pointer projections (`toBytePtr`, `toU32Ptr`, `toU64Ptr`) without integer/pointer confusion.
- **`RawPtr<T> where T <: CType`**: Generic zero-cost value wrapper around `CPointer<T>` providing `fromAddr`, `addr`, `rawU64`, `isNull`, `isNotNull`, element-stride `add(elems)`, byte-stride `byteOffset(bytes)`, `read`/`write`, and `readAt`/`writeAt`.
- **Zero-Libc Bulk Memory (`rawMemZero`, `rawMemSet`, `rawMemCopy`, `rawMemMove`, `rawMemCompare`)**: 64-bit word-strided bulk loops + byte-tail cleanup, with overlap-safe backward traversal in `rawMemMove` when `src < dst < src + bytes`. Maps 1:1 to `COMPILER_PREREQS.md` PR-5 `llvm.memset.p0.i64` / `llvm.memcpy.p0.i64` / `llvm.memmove.p0.i64` in Stage C.

### 4.2 Hardware Lock-Free Atomics (`packages/rt_mem/src/atomics.cj`)

`std.sync.AtomicUInt64` in `stdlib/libs/std/sync/atomic.cj` is a GC-heap-allocated `class` (rejected by `@NoHeapAlloc`) that hardcodes `SeqCst` (`COMPILER_PREREQS.md` Blocker 3). `rt_mem` provides zero-allocation raw-pointer atomics over `CPointer<UInt32>`, `CPointer<UInt64>`, and `CPointer<Int64>` plus embeddable `@C` value cells `AtomicWord32` (4B) and `AtomicWord64` (8B):

- **Ordering Constants**: `MEMORY_ORDER_RELAXED (0)`, `CONSUME (1)`, `ACQUIRE (2)`, `RELEASE (3)`, `ACQ_REL (4)`, `SEQ_CST (5)` — identical to C11 `__ATOMIC_*` and `packages/rt_sched/atomic_prim.cj:16-21`.
- **Dual CAS Ergonomics (Serving Both `rt_zgc` & `rt_sched`)**:
  - `atomicCasValU32/U64(ptr, expected, desired) -> prevVal` (value-returning CAS for ZGC forwarding/mark-bit loops and `FutexMutex` 3-state transitions without extra pointer indirection).
  - `atomicCasBoolU32/U64/I64(ptr, expected, desired) -> Bool` (boolean fast check for Chase-Lev `stealTop` and TTAS spinlocks).
  - `atomicCompareExchangeU32/U64(ptr, expectedInOutPtr, desired) -> Bool` (C11 `compare_exchange_strong` updating `*expectedInOutPtr` on failure).
- **RMW & Fences**: `atomicExchangeU32/U64`, `atomicFetchAddU32/U64`, `atomicFetchSubU32/U64`, `atomicFetchOrU32/U64`, `atomicFetchAndU32/U64`, `atomicFenceAcquire`, `atomicFenceRelease`, `atomicFenceSeqCst`, `cpuPause`, and HotSpot-aligned `SpinBackoff` (`spinYield.hpp:35-70`).

### 4.3 ZGC-Aligned Intrusive Doubly-Linked List & Off-Heap Slab/Arena (`intrusive_list.cj`, `mmap_arena.cj`)

- **`IntrusiveNode` (16 B) & `IntrusiveList` (32 B)**: Direct pure-Cangjie port of OpenJDK ZGC `ZList<T>` / `ZListNode<T>` (`reference/jdk/src/hotspot/share/gc/z/zList.hpp:35-125`, `wt_007_rt_int/runtime/src/Heap/z/zList.inline.hpp:15-230`):
  - **Self-Linked Unlinked Invariant**: Every unlinked `IntrusiveNode` satisfies `node.next == &node && node.prev == &node`. Double-insertion (`intrusiveListInsert*` on an already-linked node) and unlinked removal (`intrusiveListRemove` on an unlinked node) fail closed in O(1) without extra boolean flags.
  - **Arbitrary Struct Embedding (`nodeOffset`)**: `intrusiveListInit(listPtr, nodeOffsetBytes)` recovers outer `@C` struct addresses via `elemAddr = nodeAddr - nodeOffset`, allowing a single `ZPage` or `CJThread` struct to participate in multiple intrusive lists at distinct field offsets with zero wrapper allocation.
- **`MmapBumpArena` & `MmapSlabAllocator`**: Lock-free CAS bump allocator and `FutexMutex`-protected 4 KiB page slab allocator (with automatic full-page `munmap` reclamation when `freeCount == totalSlots`), replacing `Common/PageAllocator.h` (`std::mutex allocLock` + `std::list` `ManagedList`) and C++ `new`/`delete`.

### 4.4 Zero-Alloc Locks (`SpinLock`, `TicketLock`, `FutexMutex`) & Eliminating `StoreBarrierBuffer` `std::mutex` Bloat

`rt_mem` (`packages/rt_mem/src/locks.cj`) replaces every C++ lock in `cangjie-runtime` (`Common/Mutex.h`, `Base/SpinLock.h`, `Base/AtomicSpinLock.h`, `Heap/z/zLock.hpp`, `Heap/z/zStoreBarrierBuffer.hpp`):

| Lock Type | Size | Fairness | Contention Strategy | Target Use Cases in `cjcj-runtime` |
|---|---:|---|---|---|
| **`SpinLock`** | **4 B** (`UInt32`) | Unfair (high throughput) | Relaxed read TTAS + `SpinBackoff` (`PAUSE`/`YIELD` -> `sched_yield`) | Ultra-short leaf critical sections (`HandshakeState`, `ZPageTable` updates) — replaces naive TAS `AtomicSpinLock.h` & `pthread_spinlock_t` |
| **`TicketLock`** | **8 B** (`@C[align: 8]` `UInt64`, align 8) | **Strict FIFO** | `fetchAdd` low-32b ticket + proportional `cpuPause()` poll on high-32b `nowServing` + 8B-aligned 64-bit CAS `ticketLockTryLock` (AArch64 `ldaxr x3`-safe) | Fairness-sensitive scheduler runqueue / global work-stealing handoff |
| **`FutexMutex`** | **4 B** (`UInt32`) | Kernel queue | Drepper 3-state (`0=unlocked`, `1=locked`, `2=contended`): 0-syscall user-space CAS fast path -> 64-iter adaptive spin -> `rt_sys.osAddrWait32` (`SYS_futex` / `__ulock_wait2` / `WaitOnAddress`) | **Replaces `std::mutex` everywhere** (`ZLock`, `StoreBarrierBuffer::basePointerLock`, `MmapSlabAllocator`, `MutatorManager`, `Loader`) |

#### Exact `StoreBarrierBuffer` ABI Cleanup (`zStoreBarrierBuffer.hpp:50-108` vs `StoreBarrierBufferClean`)

Auditing `wt_007_rt_int/runtime/src/Heap/z/zStoreBarrierBuffer.hpp:50-108` explains the exact `+312 B .. +336 B` offset distortion noted in `#371` and `#384`:

```
Legacy C++ StoreBarrierBuffer (zStoreBarrierBuffer.hpp:50-71):
  +0 .. +511   buffer[32] (32 × 16B StoreBarrierEntry)  = 512 B
  +512 .. +519 lastProcessedColor (uintptr_t)           =   8 B  ┐
  +520 .. +527 lastInstalledColor (uintptr_t)           =   8 B  │ 312 B (x86_64 glibc)
  +528 .. +567 std::mutex basePointerLock               =  40 B* │ 320 B (aarch64 glibc: 48B mutex)
  +568 .. +823 basePointers[32] (32 × 8B zaddress)      = 256 B  ┘ 336 B (macOS arm64:   64B mutex)
  +824*        size_t current  <-- COMPILER-VISIBLE ABI OFFSET VARIES BY OS & C++ STDLIB!
  +832 .. +847 owner (8B) + detached (1B + 7B pad)      =  16 B  (Total = 848 B x86_64 / 872 B macOS)

Stage-C Pure-Cangjie StoreBarrierBufferClean (packages/rt_mem/src/locks.cj:254-264):
  +0 .. +511   buffer: VArray<StoreBarrierEntryClean, $32> = 512 B
  +512         current: UInt64                             =   8 B  <-- 100% TARGET/OS-INVARIANT (+512)!
  +520 .. +527 lastProcessedColor: UInt64                  =   8 B      (Adjacent to buffer[31] in cache!)
  +528 .. +535 lastInstalledColor: UInt64                  =   8 B
  +536 .. +791 basePointers: VArray<UInt64, $32>           = 256 B
  +792 .. +795 basePointerLock: FutexMutex                 =   4 B  <-- 4B vs 40..80B std::mutex!
  +796 .. +799 detached: UInt32                            =   4 B
  +800 .. +807 ownerMutator: UInt64                        =   8 B  (Total = 808 B on ALL 64-bit targets!)
```

1. **Stage B (Hybrid C++ Link Compatibility)**: `rt_zgc` keeps `current` at platform offset `+824` (x86_64 glibc) / `+832` (aarch64 glibc) / `+848` (macOS arm64) so existing `CJBarrierLowering.cpp` codegen links unchanged.
2. **Stage C (Zero-C++ Cleanup)**: Placing `current` immediately after `buffer[32]` at **`+512`** makes `CJBarrierLowering.cpp`'s store-buffer index offset **100% constant across Linux (glibc/musl), macOS, and Windows**, while replacing `std::mutex` with 4-byte `FutexMutex` shrinks every `StoreBarrierBuffer` by **40 bytes on x86_64 Linux, 48 bytes on AArch64 Linux, 64 bytes on macOS ARM64, and 76 bytes on Windows MSVC**.

---

## 5 · Cross-Package Coordination Contract (`rt_arch` · `rt_zgc` · `rt_sched` · `rt_obj`)

To ensure zero duplicate primitives when integrating L1–L3 packages:
- **`@rt-zgc-design` (`packages/rt_zgc/`)**: Replace the 7 Stage-0 single-threaded placeholders in `z_granule_map.cj:151-215` (`zRawLoad*`, `zRawStore*`, `zRawCasU64`, `zRawFence*`) and `calloc`/`free` (`z_granule_map.cj:55-61`) directly with `rt_mem.{atomicLoadAcquireU64, atomicStoreReleaseU64, atomicCasValU64, atomicFenceSeqCst, MmapBumpArena}` and `rt_sys.{vmemReserve, vmemCommitReserved, sysMemfdCreate}`. `ZPage` lists (`ZPageCache`) plug directly into `rt_mem.IntrusiveList`.
- **`@rt-sched-design` (`packages/rt_sched/`)**: Replace the temporary C shim `rt_sched_atomic.c` + `RawSpinMutex` (`packages/rt_sched/atomic_prim.cj:23-219`) directly with `rt_mem.{atomicLoadU64, atomicStoreU64, atomicCompareExchangeU64, atomicLoadI64, atomicStoreI64, atomicCasBoolI64, atomicFenceSeqCst, SpinLock, FutexMutex}` and `rt_asm.{CjContextX64, CjContextA64, asmCtxInit, asmCtxSwap, asmStackPivotCall}` — eliminating the last `.c` helper in `rt_sched`!
- **`@rt-arch` & `@rt-compiler-hooks`**:
  - `rt_asm` already exports `cj_call_on_system_stack` as an alias of `cj_stack_pivot_call` (`x86_64.S:95`, `aarch64.S:105`), matching `COMPILER_PREREQS.md` PR-7 (`@SystemStack` lowering) 1:1.
  - Flagged new empirical CJO bug to `@rt-compiler-hooks`: in `cjc 0.0.6`, `@C[packed]` on a struct containing `UInt64` loses packed layout (`sizeOf` reverts from `12` to `16`) when imported across a package `.cjo` boundary; PR-6 should verify `ChirTypeArena` CJO serialization of `packed` alignment.

---

## 6 · Verification & Reproducible Test Harness

Run the full L0/L1 build + assembly check + multi-threaded execution suite locally (read-only `/tmp/v006_reg_sdk/sdk/cangjie`, cleaned temp dir, zero `wt_007_*` or `/root/sdks` writes):

```bash
bash /root/cj_build/cjcj-runtime/packages/rt_mem/tests/run_tests.sh
```

What `run_tests.sh` verifies end-to-end:
1. **Assembly Budget & Dual-Arch Compilation**: Asserts `wc -l < 300` on both `x86_64.S` (`250` lines) and `aarch64.S` (`257` lines) and assembles **both** with `clang -Wall -Werror -c` (`--target=x86_64-unknown-linux-gnu` and `--target=aarch64-unknown-linux-gnu`).
2. **`rt_asm` Live Execution**: `cj_sys_syscall6` (`SYS_getpid`, `SYS_gettid`, `SYS_close(-1) == -EBADF`), `%fs:0` TLS base & ELF TCB self-pointer invariant (`*(%fs:0) == %fs:0`), monotonic `rdtsc`, `cj_stack_pivot_call` onto a 64 KiB `mmap` stack with 4 KiB `PROT_NONE` guard page verifying live `%rsp`, 10-switch cooperative `cj_ctx_init` + `cj_ctx_swap` fiber ping-pong, and `cj_safepoint_poll_trampoline` 384B frame capture + simulated ZGC colored-root self-healing.
3. **`rt_sys` Live Kernel Execution**: `vmemCommitAnon` + `MADV_DONTNEED` physical zeroing proof, `memfd_create` + `fallocate` dual-virtual-view `MAP_SHARED` coherence, 2-`eventfd` `epoll_pwait` verifying 12-byte `EpollEventX64` stride on index 0 and index 1, and `CLOCK_MONOTONIC` + `nanosleep`.
4. **`rt_mem` Live Execution & 4-Worker Contention**: `RawAddr`/`RawPtr<T>`, overlapping `rawMemMove`, 32/64-bit hardware atomics, ZGC-style `IntrusiveList` (`nodeOffset = 16`, fail-closed double-insert check) + `MmapSlabAllocator` full-page reclamation + `MmapBumpArena`, `StoreBarrierBufferClean` `current@+512` (`808 B`), and **4 concurrent workers × 25,000 iterations = 100,000 contended lock acquisitions** each on `SpinLock` (4B), `TicketLock` (8B FIFO), and `FutexMutex` (4B `SYS_futex`) with mutual-exclusion violation detectors.

---

## FALSIFIED

1. **Premise**: "`StoreBarrierBuffer` has 312 bytes of `std::mutex` bloat that all disappears when `std::mutex` is removed."  
   **Verified Truth** (`wt_007_rt_int/runtime/src/Heap/z/zStoreBarrierBuffer.hpp:50-108`): Between `buffer[32]` (`0..512`) and `current` (`+824` on x86_64 glibc, `+832` on AArch64 glibc, `+848` on Apple arm64) sit `lastProcessedColor` (8 B) + `lastInstalledColor` (8 B) + `std::mutex basePointerLock` (40 B / 48 B / 64 B) + `basePointers[32]` (256 B) = `312 / 320 / 336 B`. Moving `current` to `+512` eliminates the **312–336 B compiler-ABI offset drift** (making `current@+512` target-invariant), while replacing `std::mutex` with 4-byte `FutexMutex` shrinks `StoreBarrierBuffer` total per-thread size by **40–64 B** (`848–872 B -> 808 B`).
2. **Premise**: "`@C[packed]` structs in `cjc 0.0.6` preserve packed layout across package imports, so `struct EpollEvent { events: UInt32, data: UInt64 }` is 12 bytes everywhere."  
   **Verified Truth**: Empirically tested with `cjc 0.0.6`: importing a `@C[packed]` struct with `UInt32` + `UInt64` from a compiled `.cjo` staticlib reports `sizeOf == 16` instead of `12`, which would corrupt index >= 1 in Linux x86_64 `epoll_pwait`. Representing `EpollEventX64` as three `UInt32` fields (`events`, `dataLo`, `dataHi`) guarantees `sizeOf == 12, alignOf == 4` across all package boundaries.
3. **Premise**: "Generic `RawPtr<T>.read(): T where T <: CType` compiles directly under `@NoHeapAlloc` in `cjc 0.0.6`."  
   **Verified Truth**: `cjc 0.0.6` emits an unspecialized polymorphic fallback body containing `llvm.cj.alloca.generic` for generic `T` value returns, which `@NoHeapAlloc` rejects (`'@NoHeapAlloc' not applicable to static call closure emitted heap allocation 'llvm.cj.alloca.generic'`). Marking `RawPtr<T>.{read,write,readAt,writeAt}` `@Frozen` monomorphizes & inlines them cleanly into concrete `@NoHeapAlloc` callers without allocation, complemented by concrete `@NoHeapAlloc` `rawReadU8/U32/U64` and `rawWriteU8/U32/U64` helpers (and PR-2 in `COMPILER_PREREQS.md` should require full monomorphization or exempt `CType` stack `alloca.generic` under `--freestanding`).

