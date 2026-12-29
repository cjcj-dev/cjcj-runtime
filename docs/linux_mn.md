# Linux M:N scheduling and collection

## Dispatch and root ownership

The Linux entry point detaches the bootstrap carrier descriptor, keeps its mutator as worker zero, and starts main with a normal CJThread descriptor. The default schedule owns the worker limit. An atomic reservation precedes each additional pthread creation. The monitor does not run managed tasks or attach a mutator. The carrier opt-out uses the same allocator and collector as M:N, so the comparison isolates scheduling and I/O within this build.

A saved managed frame can restore a TLS register from the stack. Each CJThread therefore keeps its TLS address and exception state across migration. On dispatch, the runtime rebinds its allocation buffer, mutator, polling word, GC masks and native thread ID. The poll-word handoff and the collector's arming write share a per-mutator lock. Dispatch observes an outstanding pause before taking ownership of the saved stack. Nested native safe regions leave the former worker before the switch and resume on the destination worker.

During a mark pause the driver visits arguments (including the closure and thread object) and the exception root of each live task. It scans running stacks through the worker and pending or ready stacks through the saved context, including spilled registers. The frame walker checks the saved frame bounds, looks up managed PCs and decodes base and object slots. A conservative pass covers mixed native frames and spills. Candidates must pass heap and object-boundary validation. Before relocation, a second pass pins pages containing possible interior references and prunes forwardings. Cached idle descriptors are excluded.

The standalone entry path starts with 256 KiB of stack space and a 64 KiB guard margin, growing in place up to 8 MiB. Stable stacks retain the existing 1 GiB virtual reservation per descriptor. Address space usage therefore grows much faster than resident memory. This matters on hosts with a restrictive virtual-memory limit.

## Waiting for work

Sockets use one edge-triggered registration in the schedule's epoll instance. A readiness or close notification atomically claims a waiting task. The resulting ready task enters a run queue exactly once. A contended socket direction, condition, mutex or future uses a scheduler wait queue with a predicate recheck. Timers cover sleep and socket deadlines.

One idle worker publishes its intention to block before rechecking queues and timer minima. A new runnable task or earlier timer can interrupt the wait through a nonblocking eventfd. A pending flag coalesces writes until the poller drains the event. Other idle workers wait on futexes. Blocking epoll, worker sleep and monitor waits use safe regions. Under sustained load the scheduler also samples epoll every 16 dispatches. The monitor remains a fallback.

## Heap policy

A single stack reference can prevent evacuation of an entire page. In a development run at 1,024 connections a 256 MiB heap had about 20 MiB of live old objects distributed across roughly 200 MiB of retained old pages. Reducing waste in shared TLABs alone did not resolve the allocation failures.

The runtime now indexes pages at 64 KiB for heaps up to 512 MiB and 256 KiB above that. Larger objects span contiguous granules. Page tables, forwarding ranges, allocation extents and barriers use the same heap-specific shift. Standalone collector heaps created directly with `zHeapCreate` retain the original 2 MiB granules. The initial nursery threshold has an upper bound of 128 MiB and adapts after collections. The driver participates in a group of up to eight GC workers. Shared TLAB slices are 16 KiB.

Native allocation routines use a zero sentinel for retries. On exhaustion the managed allocation stubs use the preallocated out-of-memory error and transfer to the exception handler at the original managed call site.

## Regression checks

Use the native compiler SDK for `CANGJIE_HOME`. If its WASI sysroot is packaged separately, set `WASI_SDK_DIR` to the directory containing `third_party/wasi-sysroot`.

```bash
bash scripts/verify_all.sh --skip-cross
bash scripts/verify_all.sh
bash packages/rt_sched/tests/run_tests.sh
CJCJ_TEST_RUNTIME_DIR="$runtime" bash packages/rt_zgc_cycle/tests/run_tests.sh
bash tests/standalone/run_mn.sh "$runtime"
```

Here `runtime` is the directory containing the installed `libcangjie-runtime.so`. The socket test requires room for at least 2,001 open sockets. It checks identities, captured objects and per-round arrays across 12 socket and mutex rounds with alternating minor and major collections. The deadline test alternates a timed-out read with a successful read on the same fd. The OOM test covers a single oversized allocation and exhaustion with retained arrays in a spawned task. The fan-out test parks 10,000 tasks on one mutex with a four-worker limit and collects before releasing them.

See [HTTP measurements](linux_mn_http.md) for the benchmark configuration and results.
