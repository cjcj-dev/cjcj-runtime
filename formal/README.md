# Formal checks

Finite-state models of four concurrency protocols and three C state machines.
Every fixed model must satisfy its invariants over the whole reachable state
space, and every negative control (the same model with one fix switched off)
must violate a named invariant.

These are models written by hand from the source. They check the protocol
design; they do not detect the source drifting away from the model.

## Run

```sh
python3 formal/verify_formal.py        # Python 3.8+, no packages, about 1 s
python3 formal/verify_formal.py -v     # also print counterexample traces
```

The exit status is 0 only when nothing failed. `SKIP` means a tool is not
installed, and `FIND` is a known issue described below; neither fails the run.

TLC and CBMC run automatically when found:

- **TLC**: `tlc` on `PATH`, or `java` plus `tla2tools.jar` in `formal/`,
  `/usr/local/lib`, `/usr/share/java` or `/opt`, or named by `TLA2TOOLS_JAR`.
  For fixed models the runner also requires TLC's distinct-state count to equal
  the Python count, so the two versions of each model cannot diverge unnoticed.
- **CBMC**: `cbmc` on `PATH`. Each harness in `cbmc/` runs once as is and once
  with `-DBUGGY`.

In CI, make missing tools an error:

```sh
export TLA2TOOLS_JAR=/path/to/tla2tools.jar
python3 formal/verify_formal.py --require-tlc --require-cbmc
```

To run one spec by hand, from `formal/`:

```sh
java -cp "$TLA2TOOLS_JAR" tlc2.TLC PackageInitPurge
cbmc cbmc/sockbuf_refcnt.c --unwind 26 --unwinding-assertions
```

Set a `CONSTANT` toggle to `FALSE` in the `.cfg` to see its counterexample.

## Models

| Model | Source | Main invariants | Toggles |
|---|---|---|---|
| `PackageInitPurge` | `rt_loader/src/package_init.cj` | `NoStaleBind`, `NoForeignResult` | `Revalidate` |
| `TimDescGrowPurge` | [Descriptor growth](../packages/rt_loader/src/type_info_manager.cj), [generic builds](../packages/rt_loader/src/type_info_generic.cj), [image purge](../packages/rt_loader/src/type_info_registry.cj) | `NoStaleWrite`, `WriteHitsOwnDescriptor`, `NoCompactionDuringBuild` | `ReReadDescs`, `PurgeWaitsOwner` |
| `WasmReenterMonitor` | `rt_wasm/wasm_threads.cj` | `SignalNeverLost`, `NoDanglingWaiter` | `TargetedWrite` |
| `AtomicBufPool` | none in this tree | `ExclusiveOwnership`, `PooledNotActive` | `AtomicTake`, `PutAfterUse` |
| Session copy | none in this tree | one round, no overflow | retry until stable |
| Socket buffer refcount | none in this tree | no use after free, one free, no leak after close | increment from zero, closer skips its drop |
| JSON escape length | none in this tree | `6n + 2` does not wrap | 32-bit arithmetic |

The last four follow the protocol descriptions only. This repository has no
matching code, so compare them with the real implementation before relying on
them.

## Finding: a package-init waiter can sleep with no waker

`loaderPackageInitPurgeImage` zeroes the whole slot, including `PI_U_FUTEX`.
The key check after relock prevents a bad bind, but not this order:

1. A waiter samples futex value 0 and sees the slot `INITIALIZING`.
2. The owner publishes: the futex becomes 1, and nobody is asleep yet.
3. Purge zeroes the slot, so the futex is 0 again.
4. `osAddrWait32(futex, 0, 0)` matches and sleeps with no timeout.

The waiter then sleeps until the slot is reused and published, or a spurious
wake. The remedy checked here (`PurgeBumpsFutex`) keeps the futex word
monotonic: purge increments it and wakes sleepers, and
`piFindOrCreateUnit` preserves it. With that change `NoStrandedSleeper` holds.
To reproduce with TLC, add `INVARIANT NoStrandedSleeper` to
`PackageInitPurge.cfg`. Once the source is fixed, set `PurgeBumpsFutex = TRUE`
there and make the remedy the default in `verify_formal.py`.

## Limits

- Bounds are small: 4 callers, 2 slots and 2 purges for package init; 2 threads,
  nesting depth 3 and 6 descriptors for descriptor growth; 2 waiters and 2
  notifies; 3 consumers and 2 producers; 3 IO threads (2 under CBMC).
- Memory is sequentially consistent. Acquire/release ordering is not checked.
- Code that runs entirely under one lock is a single atomic step.
- Only safety is checked, apart from the stranded-sleeper probe above.
- Package init omits token-table exhaustion and cycle detection. Descriptor
  growth omits allocation failure and descriptor reuse by key.
