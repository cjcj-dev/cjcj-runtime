# `cjcj-runtime`

Self-hosted Cangjie runtime (`cangjie-runtime` rewritten in pure Cangjie with minimal target assembly and zero-FFI `std.*` bindings).

## Architecture & Audit Documents

| Document | Owner | Scope |
|---|---|---|
| [`DESIGN.md`](./DESIGN.md) | `rt-arch` | Complete runtime entrypoint inventory, shared ABI truth tables, layered package architecture (L0–L4), zero-FFI `@RuntimeFn` lowering, and Stages A/B/C bootstrap plan |
| [`docs/L0_L1_SUBSTRATE.md`](./docs/L0_L1_SUBSTRATE.md) | `rt-sys-asm` | Layer 0/1 bare-metal substrate (`rt_asm`, `rt_sys`, `rt_mem` raw pointers, atomics, spin/futex locks) |
| [`COMPILER_PREREQS.md`](./COMPILER_PREREQS.md) | `rt-compiler-hooks` | Audit of existing vs missing `cjcj` & `cjcj-llvm` primitives (`@NoHeapAlloc`, `@NoStackGrow`, `@NoWriteBarrierRec`, `--no-prelude`, `@RuntimeFn`, raw atomics) |
| [`STDLIB_FFI_MAP.md`](./STDLIB_FFI_MAP.md) | `rt-stdlib-ffi-audit` | Complete `std.*` `foreign func` / `CJ_*` inventory classified into Buckets A–D + Top 10 zero-FFI wins |

## Quick Verification (All 8 Packages + L0→L4 E2E Integration)

```bash
bash /root/cj_build/cjcj-runtime/scripts/verify_all.sh
```

Compiles and runs `rt_asm` (`<300 LOC/arch` x86_64 + aarch64), `rt_sys`, `rt_mem`, `rt_obj`, `rt_zgc`, `rt_sched`, `rt_wasm`, and `rt_api`, enforces the zero-allocation disassembly audit across all 7 native runtime archives, and executes all 6 test suites including the L0→L4 end-to-end integration test.

## Package Layout

```
packages/
├── rt_asm/    # Layer 0a: Irreducible CPU context-switch, safepoint, syscall6 & hardware atomics (<300 LOC/arch)
├── rt_sys/    # Layer 0b: Thin OS syscall/PAL bindings (mmap, futex, epoll/kqueue/IOCP, clock, TLS)
├── rt_mem/    # Layer 1a: @NoHeapAlloc raw pointers, atomics, intrusive list, spin/futex locks, mmap slab
├── rt_obj/    # Layer 1b: StateWord, BaseObject, MArray, TypeInfo (L14 IsSuperReady), GCTib, StackMap, EH LSDA
├── rt_zgc/    # Layer 2:  Pure-Cangjie Generational Concurrent ZGC (wired onto rt_mem)
├── rt_sched/  # Layer 3:  M:N CJThread scheduler, Chase-Lev work-stealing deque, Handshake, Safepoint
├── rt_api/    # Layer 4:  Acyclic ZRuntimeCallbacks wiring + pure-Cangjie CJCJ_MCC_*/CJCJ_MRT_* entrypoints
└── rt_wasm/   # Stage A:  Wasm32 self-hosted linear-memory runtime PoC (first executable bootstrap target)
```
