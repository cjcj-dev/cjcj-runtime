# `rt_sched` — Pure-Cangjie M:N Scheduler, Chase-Lev Work-Stealing Deque & Unified Handshake Prototype

> **Layer**: Layer 3 (`cjcj-runtime/packages/rt_sched/`)  
> **Owner**: `rt-sched-design`  
> **Dependencies**: Layer 1a [`rt_mem`](../rt_mem/), Layer 0b [`rt_sys`](../rt_sys/), Layer 0a [`rt_asm`](../rt_asm/) (**0 `.c` files**)  
> **Invariants Enforced**: Every function across `atomic_prim.cj`, `work_deque.cj`, `handshake.cj`, and `cjthread.cj` carries `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec` (statically verified by `cjcj`'s `ArenaNoHeapAllocChecker` & `ArenaNoWriteBarrierRecChecker`). Zero `.c` files, zero classes, zero closures, zero string interpolation, zero `ArrayList`, zero boxing, and zero interface dispatch exist anywhere in `rt_sched`.

---

## 1 · Audit Summary of Current `cangjie-runtime` (`wt_007_rt_int`)

| C++ / Asm Baseline (`wt_007_rt_int/runtime/src/`) | Key Findings & Bottlenecks | `rt_sched` Pure-Cangjie Design |
|---|---|---|
| `CJThread/src/runtime/util/queue/include/queue.h:64-258` & `processor.cpp:166-227` | Preserves 128-byte cache-line isolation between `(capacity, buf)`, `head`, and `tail`, **but** `QueuePopHead` is FIFO and performs a contended CAS on `head` even on the owner processor's local dispatch path. | [`work_deque.cj`](./work_deque.cj): 384-byte (`3 × 128 B`) `@C struct WorkStealDeque` implementing Chase & Lev (SPAA '05) / Lê et al. (PPoPP '13). Owner pushes/pops LIFO on `bottom` with **0 CAS** whenever `t < b`; thieves steal FIFO on `top` via `stealTop` / `stealHalfBatch` (`PROCESSOR_STEAL_RATIO = 2`). |
| `Mutator/Handshake.{h,cpp}` & `Mutator/FilterQueue.h` (L7 Unified Handshake) | Replaces global STW pauses with HotSpot-aligned per-mutator handshakes (`HandshakeSpinYield` + `WaitForCompletion` + 3-state `pollingWord`), **but** `FilterQueue::push`/`pop` (`FilterQueue.h:109, 184, 197`) calls C++ `new Node` / `delete` on every operation and `VM_HandshakeAllThreads` allocates `std::vector` (`Handshake.cpp:289`). | [`handshake.cj`](./handshake.cj): 100% zero-allocation port of HotSpot `handshake.cpp:109-187, 245-330, 394-446, 507-715` & `safepointMechanism.cpp:81-128`. `HandshakeFilterQueue` uses a pre-allocated slot pool with 64-bit `(epochTag: UInt32 << 32) \| slotIdx: UInt32` handles (zero `malloc`/`new`, ABA-proof), 4-byte `RawSpinMutex` instead of 40-byte `std::mutex`, and `@C` `CFunc` callbacks instead of heap closures. |
| `CJThread/src/runtime/schedule/{include/inner/cjthread.h,src/cjthread.cpp,src/processor.cpp}` (L17 256 KiB `StableStack`) | Reserves `1 GiB + page` stable VA slots (`StackReservationSlab`, 16 slots/slab) so native frames never relocate; retains up to `256 KiB` across carrier reuse (`STABLE_STACK_RETAIN_LIMIT = 256 KiB`, `cjthread.cpp:647-712`), pairs HotSpot `stackOverflow.cpp:150-246` `stackGuardExpand`/`Recover`, and caches retired carriers in lock-free `recent + spare[3]` (`processor.h:66-104`). | [`cjthread.cj`](./cjthread.cj) + [`context_switch_abi.md`](./context_switch_abi.md): Byte-exact `CJThreadControlBlock` (`thread@0x10`, `context@0x18`, `id@0x150` matching `CangjieRuntimeLayout.h:9`), atomic `ReservedSizeLatch`, `@NoHeapAlloc` 256 KiB `StableStack` reset/shrink/grow planner, HotSpot guard expand/recover state machine, `ProcessorCarrierCache`, `ProcessorRunQueue`, and 6-symbol `@FastNative` boundary to ~100 LOC `rt_asm`. |

---

## 2 · Module Inventory (0 `.c` Files — Pure Cangjie over `rt_mem` + `rt_sys` + `rt_asm`)

- [`atomic_prim.cj`](./atomic_prim.cj): Zero-C Stage-B hardware atomic, fence, monotonic clock (`clock_gettime` / `clock_nanosleep` via Layer 0a `cj_sys_syscall6` + `rt_sys.KernelTimespec`), HotSpot `SpinYield` (`4096` pauses on MP / `0` on UP → `64` `sysSchedYield`s → `1 us` sleep), and 4-byte TTAS `RawSpinMutex` wired directly onto `rt_mem`, `rt_sys`, and `rt_asm`.
- [`work_deque.cj`](./work_deque.cj): Chase-Lev lock-free work-stealing deque (`DequeRingDesc` atomic pointer publication, `dequeInit`, `pushBottom`, `popBottom`, `stealTop`, `stealHalfBatch`, `dequeGrowWithDesc` — zero whole-struct `dq.read()`/`dq.write()` across the 3 × 128 B cache-line blocks).
- [`handshake.cj`](./handshake.cj): Unified ZGC-aligned Handshake & 3-state `pollingWord` state machine (`HandshakeFilterQueue`, `HandshakeOperation`, `HandshakeState`, `HandshakeSpinYield`, `waitForCompletion`, `executeHandshakeOne`, `executeHandshakeAll`, `updatePollValues`).
- [`cjthread.cj`](./cjthread.cj): `CJThreadControlBlock`, `CJThreadContextX86_64` (`0x48` B) & `CJThreadContextAArch64` (`0xC0` B), `ReservedSizeLatch`, L17 256 KiB `StableStack` retain/shrink/grow policy, `stackGuardExpand`/`stackGuardRecover`, `ProcessorCarrierCache`, and `ProcessorRunQueue`.
- [`context_switch_abi.md`](./context_switch_abi.md): Exact binary offset & register protocol for the ~100-line `rt_asm` context-switch stub (`x86_64` SysV/Win64 & `AArch64` Linux/Darwin).
- [`tests/rt_sched_test.cj`](./tests/rt_sched_test.cj) + [`tests/run_tests.sh`](./tests/run_tests.sh): 9 unit & multi-threaded concurrency test suites covering ABI offsets, bare-metal monotonic clock/sleep positive control, Chase-Lev 20,000-task 5-thread stress, **30,000-task 5-thread live concurrent `dequeGrowWithDesc` (`16 -> 1024+`) + steal stress**, Handshake 700-round 5-thread stress, incarnation/detach safety, and 256 KiB `StableStack` retention/guard invariants.

### Live scheduler

All of the following files compile together in `rt_sched`. The assembly build also
reads the `// asm:` constants in [`sched_layout.cj`](sched_layout.cj) for each target.

| Area | Sources |
|---|---|
| ABI, hooks and shared storage | `sched_layout.cj`, `sched_state.cj`, `sched_primitives.cj` |
| CJThread creation, roots, stacks and TLS | `sched_thread.cj`, `sched_stack.cj`, `sched_tls.cj` |
| Queues, parking and wakeups | `sched_queue.cj`, `sched_reschedule.cj`, `sched_waitqueue.cj` |
| Carriers, work search and blocking calls | `sched_carrier.cj`, `sched_worker.cj`, `sched_syscall.cj` |
| Startup, monitoring and shutdown | `sched_lifecycle.cj`, `sched_monitor.cj`, `timer_live.cj` |
| Runtime initialization and arguments | `sched_runtime.cj`, `sched_args.cj` |
| Accessors, foreign threads and compiler entry points | `sched_api.cj`, `sched_foreign.cj`, `sched_mcc.cj` |

---

## 3 · Standalone Build & Test Verification (`v0.0.6 cjc`, Read-Only SDK, Zero `.c` Files)

```bash
bash /root/cj_build/cjcj-runtime/packages/rt_sched/tests/run_tests.sh
```

Or step-by-step in an isolated `/tmp/build_rt_sched` directory:

```bash
mkdir -p /tmp/build_rt_sched
SDK_DIR=/tmp/v006_reg_sdk/sdk/cangjie
ROOT=/root/cj_build/cjcj-runtime

"${SDK_DIR}/third_party/llvm/bin/clang" --target=x86_64-unknown-linux-gnu -Wall -Werror -c \
    "${ROOT}/packages/rt_asm/src/x86_64.S" -o /tmp/build_rt_sched/rt_asm_x86_64.o

"${SDK_DIR}/bin/cjc" -p "${ROOT}/packages/rt_asm/src" --output-type=staticlib -o /tmp/build_rt_sched/librt_asm.a -O2
"${SDK_DIR}/bin/cjc" -p "${ROOT}/packages/rt_sys/src" --import-path /tmp/build_rt_sched --output-type=staticlib -o /tmp/build_rt_sched/librt_sys.a -O2
"${SDK_DIR}/bin/cjc" -p "${ROOT}/packages/rt_mem/src" --import-path /tmp/build_rt_sched --output-type=staticlib -o /tmp/build_rt_sched/librt_mem.a -O2
"${SDK_DIR}/bin/cjc" -p "${ROOT}/packages/rt_sched"   --import-path /tmp/build_rt_sched --output-type=staticlib -o /tmp/build_rt_sched/librt_sched.a -O2

"${SDK_DIR}/bin/cjc" "${ROOT}/packages/rt_sched/tests/rt_sched_test.cj" \
    --import-path /tmp/build_rt_sched \
    /tmp/build_rt_sched/librt_sched.a \
    /tmp/build_rt_sched/librt_mem.a \
    /tmp/build_rt_sched/librt_sys.a \
    /tmp/build_rt_sched/librt_asm.a \
    /tmp/build_rt_sched/rt_asm_x86_64.o \
    -o /tmp/build_rt_sched/rt_sched_test -O2

LD_LIBRARY_PATH="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative" /tmp/build_rt_sched/rt_sched_test
rm -rf /tmp/build_rt_sched
```

---

## 4 · Stage-C Compiler Intrinsics Roadmap (`COMPILER_PREREQS.md`)

1. **Raw-Pointer Memory-Ordered Atomic `@Intrinsic`s (`COMPILER_PREREQS.md` PR-3)**:
   - Stage B routes all `rt_sched` atomics through `rt_mem` -> `rt_asm` hardware instructions (`lock cmpxchg`, `lock xadd`, `xchg`, `mfence` / `ldar`, `stlr`, `ldaxr`/`stlxr`, `dmb ish`) with **0 lines of C**. Stage C lowers `rt_mem.atomic*` directly to LLVM IR `load atomic` / `store atomic` / `cmpxchg` / `atomicrmw` / `fence`.
2. **CPU Spin-Pause Intrinsic (`cpuPause()`)**:
   - Lower `rt_asm.asmCpuPause()` directly to `llvm.x86.sse2.pause` (`pause`) on x86_64 and `llvm.aarch64.hint(1)` (`yield`) on AArch64.
3. **Compile-Time `offsetOf<T>("field")` / `@Align(128)` on `@C struct` Fields**:
   - Replaces manual 128-byte padding fields (`pad0_3..pad0_15` in `WorkStealDeque` and `ProcessorRunQueue`) and checks `CJTHREAD_ID_OFFSET_X86_64 == 0x150` at compile time.
4. **TLS Register Intrinsic (`currentThreadLocalData(): CPointer<UInt8>`)**:
   - Inlines `rt_asm.asmManagedTls()` (`%r15` on x86_64 / `x28` on AArch64) directly inside `@RuntimeFn` functions.
5. **Indirect `CFunc` / `@RuntimeFn` Function-Pointer Calls Without `CJ_MCC_C2NStub` (`COMPILER_PREREQS.md` PR-1)**:
   - In Stage-B `cjc 0.0.6`, calling a `CFunc` variable directly emits `CJ_MCC_C2NStub`. `rt_sched` bridges `HandshakeClosureFn` dispatch via Layer 0a `@FastNative cj_stack_pivot_call` (`packages/rt_asm/src/{x86_64.S:97,aarch64.S:107}`) so `_CN8rt_sched*` has **0 `CJ_MCC_C2NStub` relocations** and **0 `.c` files**. Once PR-1 lands `@FastNative CFunc<...>` / `@RuntimeFn` function pointers, `closureFn(thread, closureCtx)` lowers directly to an indirect register call.
