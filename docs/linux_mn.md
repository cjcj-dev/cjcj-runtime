# Linux M:N scheduling and collection

## Dispatch and root ownership

The Linux entry point detaches the bootstrap carrier descriptor, keeps its mutator as worker zero, and starts main with a normal CJThread descriptor. The default schedule owns the worker limit. An atomic reservation precedes each additional pthread creation. The monitor does not run managed tasks or attach a mutator. The carrier opt-out uses the same allocator and collector as M:N, so the comparison isolates scheduling and I/O within this build.

A saved managed frame can restore a TLS register from the stack. Each CJThread therefore keeps its TLS address and exception state across migration. On dispatch, the runtime rebinds its allocation buffer, mutator, polling word, GC masks and native thread ID. The poll-word handoff and the collector's arming write share a per-mutator lock. Dispatch observes an outstanding pause before taking ownership of the saved stack. Nested native safe regions leave the former worker before the switch and resume on the destination worker.

During a mark pause the driver visits arguments (including the closure and thread object) and the exception root of each live task. It scans running stacks through the worker and pending or ready stacks through the saved context, including spilled registers. The frame walker checks the saved frame bounds, looks up managed PCs and decodes base and object slots. A conservative pass covers mixed native frames and spills. Candidates must pass heap and object-boundary validation. Before relocation, a second pass pins pages containing possible interior references and prunes forwardings. Cached idle descriptors are excluded.

The standalone entry path starts with 256 KiB of stack space and a 64 KiB guard margin, growing in place up to 8 MiB. Stable stacks retain the existing 1 GiB virtual reservation per descriptor. Address space usage therefore grows much faster than resident memory. This matters on hosts with a restrictive virtual-memory limit.

## Waiting for work

Each managed socket gets one dormant registration in the schedule's epoll instance. On EAGAIN the waiter arms the requested directions with EPOLLONESHOT and EPOLLET. MOD checks for readiness that arrived before the park. When one waiter returns, it rearms the other direction if needed. This avoids waking the poller on every request when a socket stays readable. A readiness or close notification atomically claims a waiting task. The resulting ready task enters a run queue exactly once. A contended socket direction, condition, mutex or future uses a scheduler wait queue with a predicate recheck. Timers cover sleep and socket deadlines.

One idle worker publishes its intention to block before rechecking queues and timer minima. A new runnable task or earlier timer can interrupt the wait through a nonblocking eventfd. A pending flag coalesces writes until the poller drains the event. Other idle workers wait on futexes. Blocking epoll, worker sleep and monitor waits use safe regions. Under sustained load the scheduler also samples epoll every 16 dispatches. The monitor remains a fallback.

On a quiet schedule with a spare processor and no queued work, a split read wait can first spend up to 50 µs in ppoll inside a safe region. Kernel timer slack and scheduling can extend the actual wait. The runtime subtracts elapsed time from a finite budget and skips the shortcut for deadlines under 1 ms. Infinite waits skip timer allocation and deadline clock reads.

## Linux completion I/O

| `CJCJ_IO_URING` | M:N socket policy |
|---|---|
| unset or `auto` | Use shared epoll. See the [paired HTTP results](linux_mn_io.md). |
| `0` | Skip ring setup and use epoll. |
| `1` | Try a worker ring on the first eligible wait. A failed probe, unsupported operation or unavailable worker ring leaves epoll available. |

Each default scheduler **Thread** owns its ring. Processor migration never transfers the ring. The issuer submits one SQE at a time and drains CQEs in batches of 64. It checks completions in the dispatch loop and bounds idle waits by the next I/O deadline and 1 ms so that cross-thread closes, ordinary timers and shared readiness still make progress. An issuer with pending work cannot enter indefinite scheduler sleep. On exit the issuer cancels outstanding operations, drains them and unmaps its ring.

After EAGAIN, buffered stream reads and writes use RECV and SEND with the existing off-heap slab. Accept uses ACCEPT. The v0.0.8 TCP implementation also has a split API that releases its borrowed managed array before calling a wait function. That path uses POLL_ADD and lets the caller retry with a fresh borrow. A completion slot on the parked CJThread stack stays linked to the issuer until the kernel is done. The scheduler keeps that stack mapped while pending.

Close sets the Schdfd closing bit and advances a counter so issuers can skip scanning their lists when nothing has closed. Close and expiry request ASYNC_CANCEL on the issuer. A submitted cancel holds a second reference to the slot. The issuer waits for both CQEs in either order, preserving successful I/O if completion won the race. Only then can the task release its socket direction and slab reference. Deregistration waits for the holders before allowing fd reuse. The ring bounds outstanding operations to 1,024 per worker, leaving room for a cancellation CQE per operation.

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
CJCJ_IO_URING=0 bash tests/standalone/run_mn.sh "$runtime"
CJCJ_IO_URING=1 bash tests/standalone/run_mn.sh "$runtime"
bash packages/rt_net/tests/run_iouring_test.sh
bash tests/standalone/run_mn_io.sh "$runtime"
```

Here `runtime` is the directory containing the installed `libcangjie-runtime.so`. The socket test requires room for at least 2,001 open sockets. It checks identities, captured objects and per-round arrays across 12 socket and mutex rounds with alternating minor and major collections. The deadline test alternates a timed-out read with a successful read on the same fd. The Unix socket test parks 1,000 reads, forces both collection modes and closes half the sockets while delivering data to the rest. It also exercises full send buffers, read deadline reuse, accept timeout and close during accept. The OOM test covers a single oversized allocation and exhaustion with retained arrays in a spawned task. The fan-out test parks 10,000 tasks on one mutex with a four-worker limit and collects before releasing them.

See [HTTP measurements](linux_mn_http.md) for the benchmark configuration and results.
