# `rt_sched` — Pure-Cangjie M:N Scheduler, Work-Stealing Deque & Handshake Engine

Layer 3 scheduler package (`packages/rt_sched/`), built in pure Cangjie on top of `rt_mem`, `rt_sys`, and `rt_asm` with zero C/C++ sources.

All runtime functions in `rt_sched` carry `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec` so scheduling, work stealing, parking, and safepoint handshakes perform zero managed heap allocations.

## Module Inventory

| Area | Sources |
|---|---|
| ABI, hooks and shared storage | `sched_layout.cj`, `sched_state.cj`, `sched_primitives.cj`, `atomic_prim.cj` |
| Work-stealing deque and unified handshake | `work_deque.cj`, `handshake.cj`, `cjthread.cj`, `context_switch_abi.md` |
| CJThread creation, roots, stacks and TLS | `sched_thread.cj`, `sched_stack.cj`, `sched_tls.cj` |
| Queues, parking and wakeups | `sched_queue.cj`, `sched_reschedule.cj`, `sched_waitqueue.cj` |
| Carriers, work search, signals and blocking calls | `sched_carrier.cj`, `sched_worker.cj`, `sched_syscall.cj`, `signal_live.cj`, `width_ctl.cj`, `standalone.cj` |
| Netpoll backends | `netpoll_live.cj`, `netpoll_darwin.cj`, `netpoll_windows.cj` |
| Startup, monitoring and shutdown | `sched_lifecycle.cj`, `sched_monitor.cj`, `timer_live.cj` |
| Runtime initialization and arguments | `sched_runtime.cj`, `sched_args.cj` |
| Accessors, foreign threads and compiler entry points | `sched_api.cj`, `sched_foreign.cj`, `sched_mcc.cj` |

The assembly build reads the `// asm:` offset markers in [`sched_layout.cj`](sched_layout.cj) when lowering per-target context-switch stubs in `packages/rt_asm/`.

## Key Design Components

- **Work-stealing deque (`work_deque.cj`)**: 384-byte (`3 x 128 B` cache-line padded) `@C struct WorkStealDeque` implementing Chase-Lev LIFO owner push/pop and FIFO thief stealing with lock-free ring growth (`dequeGrowWithDesc`).
- **Unified handshake (`handshake.cj`)**: Zero-allocation per-mutator handshake and 3-state `pollingWord` state machine (`HandshakeFilterQueue`, `HandshakeOperation`, `HandshakeState`, `executeHandshakeOne`, `executeHandshakeAll`).
- **CJThread & stack retention (`cjthread.cj`, `sched_stack.cj`)**: ABI-exact `CJThreadControlBlock`, atomic `ReservedSizeLatch`, 256 KiB `StableStack` retention across carrier reuse, and `stackGuardExpand`/`stackGuardRecover`.

## Running Tests

From the repository root on Linux x86-64, with the [SDK environment](../../README.md#build) loaded:

```bash
bash packages/rt_sched/tests/run_tests.sh
```
