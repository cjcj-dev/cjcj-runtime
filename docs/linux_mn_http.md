# Linux HTTP measurements on feat/009

The final Linux x86-64 run used a shared host with affinity to logical CPUs 0–31. Each cell is a single loopback run with eight load generator threads, two seconds of warm-up and three measured seconds. The harness verified the runtime and HTTP library in the server mappings and checked the body and content length of a probe response before each run. The load generator reported zero errors for all 60 runs. Some server logs contain connection resets or broken pipes when clients disconnect at teardown.

The two modes use the same Phase 2 runtime and `server_v008_8g`. Each child received `cjHeapSize=8GB` or `cjHeapSize=256MB` explicitly. The latter exercises the default capacity even with the 8 GB executable. The optimized runs use `/tmp/http_bench/stdx_opt`. The v0.0.7 reference uses `server_v007_8g` with matching libraries. The supplied optimized binary requires a loader symbol absent from v0.0.7. Its reference column uses a separate build of the optimized HTTP source at `fa7f7dbf` with the v0.0.7 compiler and dependencies. The historical 355k RPS is context only.

The server and client shared CPU time with other jobs. These short runs can reveal large differences and failure modes. Small differences and individual tail percentiles need repeated measurements on a dedicated host.

## Findings

Stock throughput at 128 clients rose from 191k to 532k requests/s on 8 GB and from 185k to 487k on 256 MB. On 256 MB the stock p99.9 at 1,024 clients fell from 61.2 ms to 22.6 ms. The optimized 8 GB server reached 728k requests/s at 1,024 clients.

There are trade-offs. At one client M:N trailed the carrier by 11–16% across configurations. Peak RSS did not consistently improve, particularly on the smaller heap. The v0.0.7 stock server still had lower p99 at 1,024 clients on both heaps and higher throughput there on 8 GB.

## Throughput and tail latency

Each entry lists **thousands of requests per second / p99 ms / p99.9 ms**. The final column gives the ratio of M:N throughput to carrier throughput.

### 8 GB

| stdx | Clients | Carrier | M:N | v0.0.7 | Ratio |
|---|---:|---:|---:|---:|---:|
| stock | 1 | 7.4 / 0.245 / 0.480 | 6.3 / 0.269 / 0.500 | 9.7 / 0.221 / 0.342 | 0.85× |
| stock | 16 | 91.0 / 0.592 / 1.796 | 121.8 / 0.319 / 0.529 | 129.6 / 0.372 / 0.545 | 1.34× |
| stock | 128 | 191.1 / 2.210 / 4.754 | 531.9 / 0.672 / 1.727 | 328.7 / 1.356 / 3.162 | 2.78× |
| stock | 512 | 223.2 / 8.619 / 16.134 | 488.2 / 5.143 / 10.413 | 378.8 / 5.032 / 8.514 | 2.19× |
| stock | 1024 | 192.5 / 23.317 / 138.649 | 377.1 / 14.780 / 29.937 | 392.7 / 8.686 / 14.170 | 1.96× |
| optimized | 1 | 8.0 / 0.200 / 0.305 | 6.8 / 0.267 / 0.557 | 11.1 / 0.190 / 0.287 | 0.86× |
| optimized | 16 | 107.4 / 0.353 / 0.819 | 136.8 / 0.284 / 0.354 | 135.0 / 0.405 / 0.676 | 1.27× |
| optimized | 128 | 215.1 / 1.186 / 4.092 | 608.9 / 0.703 / 1.605 | 358.9 / 1.433 / 4.002 | 2.83× |
| optimized | 512 | 319.4 / 6.456 / 18.498 | 693.5 / 3.181 / 6.993 | 574.2 / 3.738 / 7.180 | 2.17× |
| optimized | 1024 | 272.9 / 15.340 / 155.243 | 727.8 / 5.412 / 11.198 | 661.1 / 5.215 / 10.509 | 2.67× |

### 256 MB

| stdx | Clients | Carrier | M:N | v0.0.7 | Ratio |
|---|---:|---:|---:|---:|---:|
| stock | 1 | 7.7 / 0.224 / 0.304 | 6.4 / 0.266 / 0.567 | 11.4 / 0.193 / 0.295 | 0.84× |
| stock | 16 | 113.2 / 0.260 / 0.542 | 132.2 / 0.297 / 0.485 | 133.7 / 0.366 / 0.577 | 1.17× |
| stock | 128 | 184.5 / 2.417 / 4.689 | 487.3 / 1.175 / 2.344 | 253.6 / 3.878 / 8.671 | 2.64× |
| stock | 512 | 199.4 / 9.115 / 14.244 | 481.5 / 7.185 / 10.224 | 320.5 / 6.835 / 12.046 | 2.42× |
| stock | 1024 | 166.1 / 27.095 / 61.186 | 382.3 / 17.916 / 22.597 | 356.5 / 11.051 / 16.949 | 2.30× |
| optimized | 1 | 8.3 / 0.203 / 0.335 | 7.4 / 0.224 / 0.286 | 11.7 / 0.182 / 0.262 | 0.89× |
| optimized | 16 | 122.7 / 0.212 / 0.438 | 143.2 / 0.278 / 0.409 | 135.6 / 0.411 / 0.765 | 1.17× |
| optimized | 128 | 209.7 / 1.262 / 3.525 | 670.7 / 0.645 / 1.666 | 409.4 / 1.364 / 3.655 | 3.20× |
| optimized | 512 | 335.6 / 7.011 / 10.850 | 659.6 / 5.655 / 8.190 | 485.7 / 4.145 / 7.071 | 1.97× |
| optimized | 1024 | 264.0 / 19.653 / 37.491 | 611.5 / 11.617 / 24.653 | 514.1 / 8.649 / 14.039 | 2.32× |

## Process footprint

Each entry gives **peak OS threads / peak resident MiB**, sampled from the server process every 40 ms. Peak RSS includes the collector, runtime, stacks and libraries. It varies with the number of allocations completed and the timing of collection. Virtual stack reservations are excluded.

| Heap | stdx | Clients | Carrier | M:N | v0.0.7 |
|---|---|---:|---:|---:|---:|
| 8GB | stock | 1 | 11 / 158 | 12 / 159 | 13 / 235 |
| 8GB | stock | 16 | 26 / 1129 | 25 / 1135 | 41 / 289 |
| 8GB | stock | 128 | 138 / 1223 | 41 / 1190 | 57 / 363 |
| 8GB | stock | 512 | 522 / 1501 | 41 / 1231 | 57 / 348 |
| 8GB | stock | 1024 | 1034 / 1514 | 41 / 1278 | 57 / 516 |
| 8GB | optimized | 1 | 11 / 130 | 13 / 115 | 13 / 184 |
| 8GB | optimized | 16 | 26 / 1128 | 26 / 1132 | 41 / 293 |
| 8GB | optimized | 128 | 138 / 1219 | 41 / 1180 | 57 / 320 |
| 8GB | optimized | 512 | 522 / 1478 | 41 / 1228 | 57 / 378 |
| 8GB | optimized | 1024 | 1034 / 1474 | 41 / 1281 | 57 / 556 |
| 256MB | stock | 1 | 11 / 96 | 12 / 96 | 27 / 77 |
| 256MB | stock | 16 | 26 / 103 | 24 / 108 | 42 / 135 |
| 256MB | stock | 128 | 138 / 132 | 41 / 172 | 57 / 218 |
| 256MB | stock | 512 | 522 / 218 | 41 / 241 | 58 / 232 |
| 256MB | stock | 1024 | 1034 / 284 | 41 / 269 | 57 / 314 |
| 256MB | optimized | 1 | 11 / 89 | 12 / 90 | 27 / 77 |
| 256MB | optimized | 16 | 26 / 102 | 25 / 110 | 42 / 129 |
| 256MB | optimized | 128 | 138 / 128 | 41 / 148 | 57 / 226 |
| 256MB | optimized | 512 | 522 / 214 | 41 / 202 | 57 / 242 |
| 256MB | optimized | 1024 | 1034 / 271 | 41 / 237 | 57 / 301 |

Separate five-second measurements read the running server's scheduler and heap counters. At c=128 and 1,024 on both heaps the stock server reached 32 workers and 32 mutators. With `cjProcessorNum=4` the optimized c=128 server used four workers and four mutators. The GC driver, seven helpers and scheduler monitor account for nine additional OS threads. The worker limit applies to managed workers. The process reached 41 OS threads.

## Profiling at c=128

With `CJCJ_SCHED_MODE` unset and four workers, an independent trace verified 2,048 response bodies on 128 persistent sockets. It recorded exactly 130 distinct EPOLLET additions covering the 128 sockets, listener and eventfd. There was one epoll instance, one eventfd and no ppoll.

The optimized M:N server on 256 MB made one `epoll_create1`, one `eventfd2`, 219 `epoll_ctl` and 209 `epoll_pwait` calls across startup, load and shutdown in an independent `strace -f -c` run. It made zero `ppoll` calls. The corresponding carrier trace included five `ppoll` calls. Trace overhead changes the workload substantially.

The principal syscall costs were 18,227 sends and 18,359 receives. Together these consumed 83.5% of traced syscall time. Futex waits accounted for 10.6%. In a separate user-space `perf report` sample (657 samples, no lost samples), the syscall wrapper accounted for 10.1%, atomic CAS for 3.0%, memory clearing for 2.9%, HTTP string hashing for 2.4%, loader pinning for 2.1% and header parsing for 2.0%. These suggest measuring batched send/receive completions and buffer lifetime costs in Phase 3. These measurements do not establish a nanosecond context switch or wake-up bound.
