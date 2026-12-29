# Marking and weak-reference benchmarks

Run from the repository root with the compiler SDK selected.

```bash
source /tmp/cjcj_v008_rel/sdk/cangjie/envsetup.sh
bash packages/rt_zgc_cycle/tests/run_mark_bench.sh 4a1f865784 7
bash packages/rt_zgc_cycle/tests/run_mark_bench.sh 4a1f865784 10
```

The runner builds both versions with the package suite's isolated engine
and shared dependencies. Each pair uses fresh processes and alternates
which engine goes first. Both engines start the helper pool and use their
own dispatch policies. Temporary instrumentation measures elapsed time in
mark-follow and weak clearing, including worker dispatch and join.
The heap's pause counter covers all pauses in the collection.

## Results against 4a1f865784

The two runs above produced 17 pairs on a shared Linux x86-64 host with
32 logical CPUs (AMD Ryzen 9 9950X3D) and Cangjie 0.0.8. Times are medians.
Speedups divide the baseline median by the candidate median.

| Measurement | Baseline | Candidate | Speedup | Pairs faster |
| --- | ---: | ---: | ---: | ---: |
| Cross-page tree mark-follow | 126.60 ms | 46.65 ms | 2.71× | 17/17 |
| Object array mark-follow | 109.31 ms | 21.12 ms | 5.18× | 16/17 |
| Weak clearing | 7.68 ms | 1.73 ms | 4.45× | 16/17 |
| Total paused time in the weak workload | 8.29 ms | 2.60 ms | 3.19× | 16/17 |

- The tree has 2,097,152 nodes with siblings on different 2 MiB pages.
  The array has 1,048,576 slots, each pointing to a two-node chain.
  Both cases check the exact number of marked objects.
- The weak workload keeps 524,288 wrappers alive across one minor
  collection and verifies that every weak-only target was cleared.
- The tight-heap stress case runs four mutators for 60 collections and
  a final major collection. Mark continuations totaled 38 on the baseline
  and zero on the candidate. Median pauses per run fell from 207 to 205.
  The median of the per-run maximum pauses rose from 2.88 to 4.36 ms.
  Host load varied and the runs complete different amounts of mutator
  work, so this test cannot establish a throughput gain.
- The termination barrier waits for all workers to drain their stacks. A stopped mutator can
  still publish a final batch. The driver traces up to 8 KiB of objects
  before resuming concurrent marking for larger batches.
