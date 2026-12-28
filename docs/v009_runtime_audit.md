# v0.0.9 runtime audit and performance wave 5

The audit covers the 35 first-parent merges affecting `runtime/` on December 21–28, 2026. The comparison used `feat/009` at `5453dfc` and the local upstream checkout at `268d60fe66`. Of these merges, 13 required changes, 11 already had equivalent safeguards and 11 concerned mechanisms absent from the pure Cangjie runtime. No performance candidate met the retention criterion.

## Scope and disposition

```sh
git -C /root/cj_build/wt_009_stdlib log --first-parent --since="2026-12-20" --format="%h %cs %s" upstream/main -- runtime/
git -C /root/cj_build/wt_009_stdlib diff "${merge}^1" "$merge" -- runtime/
```

The second command was applied to each merge. File references below are relative to `packages/` in the resulting worktree. The decision concerns the specific upstream failure mode. A compile-only target does not establish runtime behavior on that host.

| PR | Merge | Disposition | Pure Cangjie path and finding |
|---|---|---|---|
| !2480 | 268d60fe66 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_zgc_cycle/src/z_mcc_runtime.cj:1569` emits CJHD0001 page statistics and a local byte count. `rt_diag/src/diag.cj:206` emits a diagnostic header. Neither writes local object records or selects CANGJIE PROFILE 1.0.3. |
| !2235 | b600d9d033 | ALREADY-SAFE-WITH-FILE:LINE | `rt_zgc_cycle/src/z_mcc_barriers.cj:1002` routes local destinations with references to `zCopyMaybeLocalStructImpl` in `rt_zgc_cycle/src/z_mcc_local.cj:861`. Added a plain reference and scalar payload assertion. |
| !2464 | 05b22114bb | PORTED | `rt_api/src/rt_apply.cj:59,101` uses the active constructor size and bitmap for reads into a zeroed buffer large enough for either layout. Both receiver and argument use this path. Bad tags and missing layouts fail before invocation. |
| !2448 | 76948969a0 | ALREADY-SAFE-WITH-FILE:LINE | `rt_sched/netpoll_live.cj:142` creates the epoll descriptor with EPOLL_CLOEXEC. |
| !2445 | 739885cb01 | ALREADY-SAFE-WITH-FILE:LINE | `rt_sched/sched_live.cj:5358,5447` bounds frame walks and uses UInt64 for snapshot indexing. There is no GWP sampling counter or separate ThreadCreatorInfo unwind loop. |
| !2435 | 4944e695c9 | PORTED | `rt_loader/src/reflect_runtime.cj:244` keeps the receiver live and pins its heap page across allocation and the field copy. The pin is released even on allocation failure. Static and local addresses skip the pin. Hook wiring is in `rt_api/src/rt_loader_hooks.cj:36,98`. |
| !2432 | 42a93682e4 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_sched/sched_live.cj:5383,5447` writes caller-provided snapshot and PC buffers. No private raw-pointer region, large-object detour or saferegion commit ordering exists here. |
| !2262 | e6607dbcbe | PORTED | `rt_obj/object_header.cj:803` and `rt_loader/src/type_info.cj:328` already use unsigned counts. `rt_loader/src/type_info_manager.cj:1007` enforces the final UInt8 limit of 255 before descriptor construction. |
| !2428 | 4edf1cff03 | PORTED | `rt_loader/src/type_info_manager.cj:1919,2053` holds the dispatch reader count across extension lookup, callbacks and result extraction. Image purge waits for readers. A callback can re-enter lookup without taking a writer lock. |
| !2429 | 3b57e0f77e | ALREADY-SAFE-WITH-FILE:LINE | `rt_sched/sched_live.cj:2099,2132` wakes a foreign owner directly on both ready and batch paths before any queue insertion. |
| !2383 | e1dad489b9 | ALREADY-SAFE-WITH-FILE:LINE | `rt_zgc_cycle/src/z_mcc_runtime.cj:1605` checks a direct write for full length and leaves the caller's descriptor open. `rt_sched/sched_live.cj:2051` restores running state and propagates callback failure. |
| !2422 | dd7bf65609 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_eh/src/stack_stream.cj:603` passes diagnostic data to typed hooks. `rt_diag/src/diag.cj:136` writes bytes. No dynamic printf format string is evaluated. |
| !2402 | d7cad7ed04 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_zgc_cycle/src/z_mcc_runtime.cj:764` removes a generation-checked indexed handle in constant time. There is no linear mutator root vector erase. `rt_api/src/rt_apply.cj:141` releases registrations in reverse order. |
| !2414 | 272eeb042d | PORTED | `rt_loader/src/type_info.cj:383` distinguishes formal constraints from open applications. Only fixed, unconditional interfaces owned by the template are considered for an open application. |
| !2401 | ba1b7fca80 | PORTED | `rt_api/src/rt_apply.cj:59,119,141,224` roots and pins each managed reference in a native snapshot, including duplicates. A reference-bearing struct receiver uses a pinned typed copy so GC can discover writes. The supported calls clean up on success and validation failure. |
| !2398 | 5126574c4a | PORTED | `rt_sched/sched_live.cj:5395` accepts a saved remote frame only for pending or ready threads with both PC and FP set. Uses architecture-specific offsets and does not walk another thread's live stack. |
| !2403 | d0cdaf7679 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_api/src/rt_apply.cj:170` rejects non-Unit hidden return buffers before dispatch. No dynamic managed sret slot is exposed to allocation or relocation. |
| !2406 | 093c9ff174 | PORTED | `rt_api/src/rt_apply.cj:101,189` selects a tag, zero, associated reference, managed object or copied record by receiver ABI. Mutating value methods get the extra null base word. |
| !2392 | 1e088402d0 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_api/src/rt_apply.cj:170` excludes VArray results. There is no VArray return conversion choosing between a register pointer and sret storage. |
| !2084 | 2f569cbac2 | ALREADY-SAFE-WITH-FILE:LINE | `rt_loader/src/type_info.cj:349,415,435,466` checks tuple kinds, rejects implicit interface boxing, handles closure signatures and variance, and excludes temporary enums from Object. `rt_loader/src/type_info_manager.cj:1689` checks the actual tuple kind. |
| !2297 | 36379df0e5 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_zgc_cycle/src/z_mcc_runtime.cj:1679` uses integer thresholds. There is no strtod growth factor or floating weighted conversion. |
| !2300 | 7d160d1fcf | ALREADY-SAFE-WITH-FILE:LINE | `rt_zgc_cycle/src/z_driver.cj:573` clears weak references while stopped before finalizer processing. `rt_zgc_cycle/src/z_mcc_runtime.cj:1305` handles weak entries. The existing test at `rt_zgc_cycle/tests/rt_zgc_cycle_test.cj:1622` covers 5,000 entries across two collections. |
| !2405 | 3264591f10 | PORTED | `rt_loader/src/type_info_manager.cj:2053` checks Nothing against transitive class and interface bounds with cycle detection. Missing reflection and static members fail the constraint. Both method and template checks use it. Ordinary bottom subtyping remains intact. |
| !2385 | fbe521cade | ALREADY-SAFE-WITH-FILE:LINE | `rt_sync/src/sync_live.cj:252` delegates to `rt_sched/sched_live.cj:3529`. Both wake-all loops save the successor, including before skipping a timer that won the race. |
| !2386 | a54f2f726e | PORTED | `rt_sched/sched_live.cj:2981,3016,5183` preserves foreign-owner teardown, rejects invalid/default handles, claims UI stop with CAS and prevents startup from overwriting EXITING. No native submodel registry or condition-variable handoff exists. |
| !2191 | 077831394f | PORTED | `rt_loader/src/type_info_manager.cj:1218` requires the declaring metadata and concrete arguments. `rt_zgc_cycle/src/z_mcc_alloc.cj:416` checks start and length by subtraction before allocation. Both respect nonzero slices. `rt_loader/src/reflect_runtime.cj:244,276` guards failed and zero-width copies. |
| !2388 | b166702e4c | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_sched/sched_live.cj:2645` runs the processor loop. There is no TryRunCJSingleModeThread retry expression or nullable priority callback. |
| !2365 | 22f0ca3306 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_api/src/rt_apply.cj:170` excludes known generic struct returns. There is no generic struct sret conversion. |
| !2400 | f3b4ecd9a2 | PORTED | `rt_loader/src/type_info_manager.cj:910,1007` validates variadic counts and fixed template counts before narrowing. The later !2262 unsigned limit supersedes the signed limit in this merge. |
| !2394 | 572721c5a1 | ALREADY-SAFE-WITH-FILE:LINE | `rt_api/src/rt_carrier.cj:428` attaches the finalizer carrier before invoking callbacks. `rt_sched/sched_live.cj:5499` publishes RUNNING for that carrier and its CJThread. |
| !2368 | ea73b3caca | ALREADY-SAFE-WITH-FILE:LINE | `rt_obj/eh_lsda.cj:84,225,359` decodes signed 64-bit LEB128, checks action bounds, advances relative to the offset operand and caps chain traversal at 4,096 steps. |
| !2243 | c148bcd673 | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_zgc_cycle/src/z_mcc_alloc.cj:471` counts overlapping page borrows. The sampled GWP-ASan canary map and its borrow epoch are absent. |
| !2240 | 7c566cc5b4 | ALREADY-SAFE-WITH-FILE:LINE | `rt_diag/src/diag.cj:231` reserves one PC/TID slot atomically and checks capacity before writing. No variable frame batch is appended. |
| !2391 | 95c35ef34a | NOT-APPLICABLE-TO-PURE-CJ-RT | `rt_sched/sched_live.cj:5383,5447` clears the supplied record, checks output capacity and writes PCs directly. It never allocates nested name, file or method arrays. |
| !2374 | 2bf4bf9f8d | PORTED | `rt_loader/src/reflect_runtime.cj:730` already rejects unbound generic arguments. `rt_api/src/rt_apply.cj:170,192,245` now guards direct calls too and keeps the object header for unknown-size receivers. The versioned flag is bit 22 at `rt_loader/src/reflect_runtime.cj:38`. |

## Regression evidence

The failing checks ran with the corresponding pre-fix code and the new probes. The native test executable for reflected calls also ran unchanged against the original and patched shared libraries. The metadata tests use constructed records so the assertions target the runtime independently of compiler emission.

| Probe | Before | After |
|---|---|---|
| Loader interface enumeration, !2428 | The where callback saw zero readers. | The callback observes an active image reader. |
| Loader field read, !2435 | The allocation hook poisoned the unprotected source. Boxing returned 0 for 456. | Boxing returns 456 and the hook counts balance. |
| Loader subtype, !2414 | Formal upper bound and fixed open interface both failed. | Both pass and the conditional interface is skipped. |
| Loader generic constraints, !2405 | Nothing passed missing reflection, inherited static and extended interface static bounds. | Those cases fail validation. An empty reflected bound passes. |
| Loader reflective construction, !2191 | Missing table, missing declaration, unsatisfied bound and wrapping slice returned descriptors. A valid subview failed. | All five expectations pass. The existing positive fixture now provides the declaration. |
| Loader arity, !2400 and !2262 | A 256-argument function descriptor was created with a truncated count. | 255 round-trips. 256 returns null. |
| ZGC cycle mcc-alloc, !2191 | Oversized and wrapping views returned objects, 2 failures in 47 checks. | 47/47 including both negatives and a valid offset slice. |
| Scheduler lifecycle and snapshot, !2386 and !2398 | Foreign stop changed state from 0 to 5. A PC without an FP yielded one frame. | Foreign state is unchanged. Incomplete context yields zero frames and the complete parked context reports its saved PC. |
| Standalone reflected ABI, !2464, !2401 and !2406 | Record probe returned 1, invalid tag reached the callee, tag-only receiver was an address, mutable receiver returned 0, pair returned 0 and roots check failed. | `record=3 invalid=0 tag=1 mut=4` and `roots=true pair=3`. The 16-byte constructor has two sentinel words after it. Both independent 32-byte snapshots see zeros there. Two export slots are occupied during the call and both are reusable afterward. |
| Direct generic call, !2374 | After receiver conversion alone the open and concrete probes both returned 1. | `unbound=0 concrete=1`. |

The loader red run reported 681 passed and 13 failed. The final run reported 694 passed and zero failed. The callback and allocation probes check the required lifetime protocol deterministically. They do not simulate every concurrent unloading or relocation interleaving.

## Verification

The bootstrap SDK under `/tmp/v009_bp_rt` used symlinks to `/tmp/cjc_asm_syntax_sdk` with `modules` from `/tmp/cjcj-sdk` and `runtime` from `/root/cj_build/bench_v008/native_v008`. Native execution used the newly installed runtime with the bootstrap standard libraries. All build and test output was directed to scratch. The compiler crashed during parallel OHOS x86-64 preparation. A serial retry with a 64 MiB stack succeeded. The complete verification command then passed using the same build root.

| Check | Result |
|---|---|
| `bash scripts/verify_all.sh --build-root "$W/verify"`, W set to the scratch directory | 13/13. Native Linux x64 build and install, 13 modules, whole-archive link, `forbidden_symbols=0`. Ten cross object builds and two WASI builds passed. |
| Cross object builds | Linux arm64, Darwin arm64 and x64, Windows x64, Android arm64, OHOS arm64 and x86-64, iOS arm64, and iOS simulator arm64 and x86-64. |
| Wasmtime | 58/58 threads OFF and 58/58 threads ON. |
| `bash packages/rt_zgc_cycle/tests/run_tests.sh` | 26/26 suites with 516 checks. Audit found zero forbidden relocations. The forbidden-call control and both deliberate mutations were detected. |
| `bash packages/rt_zgc/tests/run_tests.sh` | 22/22, with the hard-coded temporary build path redirected into scratch. |
| `bash packages/rt_loader/tests/run_tests.sh` | 694/694. An isolated package name keeps generated startup calls on the host loader. |
| `packages/rt_sched/tests/rt_sched_test.cj` | 13/13 suites. Compiled at -O2 with the scheduler, memory, syscall and assembly archives, x86-64 assembly objects, hidden archive symbols and libatomic. |
| `bash tests/standalone/run_tests.sh -O2` | 16/16 programs plus the 2, 4 and 64 MiB startup heap fixtures. |
| Dynamic symbol comparison | Sorted defined names containing `MRT_` from `nm -D --defined-only` are identical, 31 before and 31 after. Zero aliases added. |
| `zTryAllocRaw` | No source changes to `rt_zgc_cycle/src/z_mutator.cj:573`. The Linux x64 bytes from `objdump -d --disassemble=_CN12rt_zgc_cycle12zTryAllocRawHmmb` match the original build exactly. 45 bytes, zero calls and SHA-256 `0d2e9ad4286948738d2a901be0e1deacb8f2cae9eacf29ea61197581e0f5ff72`. |
| Worktree | `git diff --check` passed. No commit or push. |

## Performance wave 5

Callgrind attributed 15,739,064 and 14,768,686 instructions in the mark profile to inlined object-header work in `zHealPageFields` and `zFollowWorker` at `rt_zgc_cycle/src/z_driver.cj:676,396`. Both experiments used hardware trailing-zero counting for inline reference masks. The profile used `mark 1 liveobjs=40000 iters=10000 fullgcs=2`. Each build returned checksum 85114798922930.

| Build | Callgrind instructions | Decision |
|---|---:|---|
| A, backports before final generic and scheduler guard refinements | 192,058,785 | Control |
| B, mark and heal | 149,286,343 | Dropped. Three mark wins, one spawn win, zero subtype wins. |
| C, mark only | 168,797,587 | Dropped. Five mark wins, one win each for map, spawn and subtype. |

The timing harness ran identical -O2 executables with the selected library first on LD_LIBRARY_PATH, `cjHeapSize=256MB` and `taskset -c 0,2,5,6`. Each workload used five pairs in AB, BA, AB, BA, AB order. Each pair launched fresh processes. For C the second build was C. The final comparison uses the original HEAD library as control and the verified runtime with both experiments removed. The machine was shared. Use within-pair ratios because absolute times varied across runs.

| Workload | Executable source and arguments | Metric | Checksum |
|---|---|---|---:|
| tree | `r2_young_churn.cj 1 depth=17 longdepth=17 mixn=1000000 mixring=50000` | NS | 97405623317810 |
| map | `r6_map_string_mid.cj 1 mapops=350000 window=50000 sortn=80000 qops=500000 qwin=40000` | NS | 9567835368234 |
| mark | `r3_oldgen_pause.cj 1 liveobjs=400000 iters=100000 fullgcs=6` | full_gc_ns | 82143797099856 |
| spawn | `tests/runtime_lookup_bench.cj spawn`, 8,000 spawn/join pairs | NS | 8000 |
| subtype | `tests/runtime_lookup_bench.cj subtype`, 20 million alternating queries | NS | 10000000 |

The first three sources are in `/root/cj_build/bench_v008/suites/s1_runtime`. Each cell below gives control / test milliseconds in pair order regardless of execution order. The ratio is the median of the five individual control/test ratios. Values above 1 favor the test.

| Test | Workload | Pair 1 | Pair 2 | Pair 3 | Pair 4 | Pair 5 | Median ms | Ratio | Wins |
|---|---|---|---|---|---|---|---|---:|---:|
| B | tree | 186.85 / 190.07 | 166.32 / 203.40 | 158.63 / 173.82 | 171.88 / 163.80 | 157.65 / 149.28 | 166.32 / 173.82 | 0.983 | 2/5 |
| B | map | 321.16 / 262.05 | 269.04 / 281.90 | 271.14 / 251.87 | 284.60 / 300.45 | 266.11 / 272.15 | 271.14 / 272.15 | 0.978 | 2/5 |
| B | mark | 49.44 / 52.36 | 53.99 / 46.95 | 55.42 / 42.92 | 50.96 / 49.88 | 52.20 / 54.47 | 52.20 / 49.88 | 1.022 | 3/5 |
| B | spawn | 281.31 / 298.12 | 280.42 / 326.88 | 282.26 / 274.81 | 287.04 / 298.18 | 310.53 / 331.38 | 282.26 / 298.18 | 0.944 | 1/5 |
| B | subtype | 54.61 / 62.62 | 54.69 / 65.50 | 62.90 / 69.27 | 63.99 / 67.59 | 62.99 / 73.15 | 62.90 / 67.59 | 0.872 | 0/5 |
| C | tree | 180.46 / 154.19 | 125.98 / 135.58 | 130.42 / 129.73 | 114.36 / 125.90 | 136.67 / 133.16 | 130.42 / 133.16 | 1.005 | 3/5 |
| C | map | 199.16 / 204.27 | 206.72 / 289.46 | 189.65 / 238.71 | 265.63 / 219.38 | 244.04 / 247.77 | 206.72 / 238.71 | 0.975 | 1/5 |
| C | mark | 56.06 / 49.35 | 56.35 / 54.31 | 51.24 / 40.74 | 47.74 / 41.63 | 46.38 / 44.13 | 51.24 / 44.13 | 1.136 | 5/5 |
| C | spawn | 228.14 / 244.08 | 228.20 / 236.71 | 203.65 / 225.68 | 241.73 / 269.77 | 387.11 / 288.64 | 228.20 / 244.08 | 0.935 | 1/5 |
| C | subtype | 34.06 / 43.55 | 33.87 / 40.36 | 32.97 / 33.18 | 33.03 / 32.66 | 32.52 / 36.39 | 33.03 / 36.39 | 0.894 | 1/5 |
| Final | tree | 149.31 / 132.45 | 127.06 / 126.34 | 127.21 / 122.42 | 145.88 / 134.32 | 116.74 / 113.65 | 127.21 / 126.34 | 1.039 | 5/5 |
| Final | map | 245.14 / 236.67 | 204.34 / 234.25 | 217.49 / 250.73 | 240.72 / 209.80 | 230.95 / 259.84 | 230.95 / 236.67 | 0.889 | 2/5 |
| Final | mark | 40.79 / 47.29 | 50.88 / 51.45 | 49.27 / 49.90 | 58.75 / 56.89 | 67.46 / 67.28 | 50.88 / 51.45 | 0.989 | 2/5 |
| Final | spawn | 296.60 / 292.99 | 317.97 / 288.37 | 319.24 / 263.88 | 282.35 / 265.61 | 262.45 / 264.13 | 296.60 / 265.61 | 1.063 | 4/5 |
| Final | subtype | 47.12 / 39.22 | 45.66 / 36.64 | 42.27 / 32.93 | 34.87 / 39.77 | 33.78 / 34.81 | 42.27 / 36.64 | 1.202 | 3/5 |


The first five final pairs showed slower map and mark medians. An additional 15 pairs on those two workloads began with the test build and alternated order. Pooling the two runs gives ten starts per build for each workload.

| Final vs HEAD | Additional 15 paired ratio | Additional wins | Pooled control / final median ms | Pooled paired ratio | Pooled wins |
|---|---:|---:|---:|---:|---:|
| map | 1.016 | 8/15 | 248.659 / 278.939 | 0.998 | 10/20 |
| mark | 0.962 | 6/15 | 50.775 / 51.789 | 0.980 | 8/20 |

The pooled ratios correspond to about 0.2% slower map and 2.0% slower mark paired times. The small mark profile counted 192,055,825 instructions on HEAD and 192,058,606 on the verified build, with matching checksums. The timing differences do not establish a consistent speedup or rule out a regression. Both exploratory edits to `z_driver.cj` were removed. No performance-only runtime change remains.
