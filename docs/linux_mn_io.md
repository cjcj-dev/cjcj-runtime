# Linux M:N socket A/B measurements

**Keep shared epoll as the default.** Set `CJCJ_IO_URING=1` to request worker rings. Rings gained 9.5–11.1% at 16 clients but lost 23.2–26.1% at 128. They also lost throughput at 512 and 1,024 on both heaps. Some tail latencies improved, including 8 GB p99 at 1,024 (3.987 ms with rings versus 6.233 ms with epoll). A listening worker with an outstanding accept still wakes for bounded ring waits, which adds syscalls even with one client.

## Throughput and latency

The 100 untraced backend runs completed 85,766,676 requests with zero load-generator errors. The 100 separate traced runs also reported zero errors. The highest sampled server thread count was 41. The [per-run CSV](linux_mn_io.csv) includes the 20 single-connection control runs.

Each row gives the median RPS and latency percentiles of five runs. Max and threads are the largest observed across those runs. Calls/req is the median of five separate traced runs. The percentage compares median RPS with epoll at the same heap and concurrency.

### 8GB

| Clients | Backend | RPS | Change | p50 ms | p99 ms | p99.9 ms | Max ms | Threads | Calls/req |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | epoll | 9,106.0 | — | 0.103 | 0.204 | 0.251 | 1.300 | 12 | 2.164 |
| 1 | ring | 9,317.5 | +2.3% | 0.102 | 0.199 | 0.246 | 1.433 | 13 | 3.096 |
| 16 | epoll | 132,059.5 | — | 0.103 | 0.281 | 0.352 | 2.465 | 26 | 2.103 |
| 16 | ring | 144,650.0 | +9.5% | 0.109 | 0.217 | 0.354 | 42.970 | 27 | 2.106 |
| 128 | epoll | 759,047.0 | — | 0.133 | 0.548 | 1.508 | 12.022 | 41 | 2.231 |
| 128 | ring | 560,807.5 | -26.1% | 0.211 | 0.791 | 2.843 | 12.014 | 41 | 2.256 |
| 512 | epoll | 804,069.5 | — | 0.518 | 2.742 | 6.654 | 29.699 | 41 | 2.400 |
| 512 | ring | 632,376.5 | -21.4% | 0.781 | 1.962 | 5.080 | 135.218 | 41 | 2.422 |
| 1024 | epoll | 729,355.0 | — | 1.090 | 6.233 | 15.573 | 43.346 | 41 | 2.382 |
| 1024 | ring | 630,526.0 | -13.6% | 1.562 | 3.987 | 12.573 | 72.774 | 41 | 2.424 |

### 256MB

| Clients | Backend | RPS | Change | p50 ms | p99 ms | p99.9 ms | Max ms | Threads | Calls/req |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | epoll | 9,082.0 | — | 0.104 | 0.206 | 0.260 | 6.008 | 12 | 2.193 |
| 1 | ring | 9,041.5 | -0.4% | 0.104 | 0.203 | 0.254 | 4.181 | 13 | 3.149 |
| 16 | epoll | 140,969.0 | — | 0.094 | 0.270 | 0.384 | 1.388 | 25 | 2.137 |
| 16 | ring | 156,652.0 | +11.1% | 0.103 | 0.175 | 0.353 | 2.220 | 27 | 2.134 |
| 128 | epoll | 731,200.0 | — | 0.132 | 0.671 | 1.749 | 9.034 | 41 | 2.277 |
| 128 | ring | 561,773.0 | -23.2% | 0.207 | 0.996 | 2.175 | 8.584 | 41 | 2.315 |
| 512 | epoll | 716,785.0 | — | 0.516 | 4.727 | 7.212 | 17.404 | 41 | 2.441 |
| 512 | ring | 617,900.5 | -13.8% | 0.744 | 5.036 | 6.501 | 23.518 | 41 | 2.460 |
| 1024 | epoll | 639,983.0 | — | 1.066 | 10.088 | 13.882 | 30.859 | 41 | 2.453 |
| 1024 | ring | 609,003.0 | -4.8% | 1.429 | 10.367 | 12.828 | 34.480 | 41 | 2.521 |

## Single connection controls

Control runs used the same server and HTTP library. The baseline is M:N at `069e486` with the Phase 2 socket path. Carrier mode uses the final build with `CJCJ_SCHED_MODE=carrier`.

| Heap | Baseline RPS | Carrier RPS | New epoll RPS | vs baseline | vs carrier |
|---|---:|---:|---:|---:|---:|
| 8GB | 8,023.5 | 9,504.5 | 9,106.0 | +13.5% | -4.2% |
| 256MB | 7,807.5 | 9,114.0 | 9,082.0 | +16.3% | -0.4% |

The main comparison leaves a 4.2% gap to carrier mode on 8 GB and 0.4% on 256 MB. A separate five-round follow-up tested whether extending the quiet read wait helped. With 0.35 s warm-up and 1.3 s measured, the median RPS for 50 µs, 200 µs and carrier were 9,005.4, 9,040.0 and 9,032.3 on 8 GB, and 8,863.8, 8,842.3 and 8,939.2 on 256 MB. The longer wait gave no consistent improvement. The shipped limit stays at 50 µs. The variation between runs makes small differences uncertain.

## Method

- Linux 6.18.64.2 WSL2 x86-64, CPUs 0–31. Client and server shared the host. Before each run the harness waited for other HTTP runs and compiler jobs to finish and required at least 85% CPU idle over 160 ms. The CSV records the pre-run samples. This cannot exclude interference during a run.
- Fresh `/tmp/http_bench/server_v008_8g` processes used the v0.0.8 SDK, `stdx_opt` and explicit `cjHeapSize=8GB` or `256MB` (the default capacity). Worker count followed the runtime default. The harness checked the mapped libraries, response body and content length and checked for a live ring fd after a probe request in every forced run. It verified that there were no live rings in the controls.
- Five paired rounds alternated the order of `CJCJ_IO_URING=0` and `1` between rounds and heaps. Heap order and concurrency order reversed on even rounds. The command was `loadgen PORT 8 CLIENTS 2 0.8` with 0.8 s warm-up and 2 s measured. The generator caps its threads at the connection count. Server thread samples came from `/proc/PID/status` every 25 ms.
- For syscall counts the harness attached `strace -f -c -p PID` after the probe and ran `loadgen PORT 8 CLIENTS 1 0` on a fresh server. The numerator includes server connection handling, worker startup and polling until detach. The denominator is successful requests in that replay. Tracing slows connection establishment and can limit achieved concurrency, particularly at 512 and 1,024. These ratios describe the traced workloads. The latency and throughput columns use only untraced runs.
- The SDK TCP fast path sends and receives with nonblocking syscalls and releases the borrowed array before waiting. Worker rings handle accept and readiness waits in this benchmark. The buffered socket stress test separately exercises direct RECV and SEND completions. The short idle read wait and dormant epoll registrations apply to both backend settings. See [scheduler and socket design](linux_mn.md).

## SHA-256 of measured binaries

| Artifact | SHA-256 |
|---|---|
| server_v008_8g | `06a8f41f28768d5d4c2661da050a02f580392ee2f900170e76d949867501b539` |
| loadgen | `2c1eab33bbba4be43fc24cf068d53c58b63165763818b9519db4118dfb3824ae` |
| libcangjie-runtime.so | `e4e13912702da1ff568fcaf94c97ad9e34523628842daaaabda5112b0d2d24f4` |
| baseline runtime | `c62d620512cf818bc33d02f2f23a6c8d6154528e7c34b318121d87ee91687a17` |
| libstdx.net.http.so | `76d1b04c04feb4892df1876f7a1e6b8aaa27fc24b4d0fa0175266b12662d182d` |
