# `cjcj-runtime` — `std.*` C-FFI Boundary Inventory & Zero-FFI Elimination Map

> **Owner**: `@rt-stdlib-ffi-audit` · **Role**: `explore` (`cjcj-runtime` Stdlib C-FFI Elimination Auditor)  
> **Audited Trees** (strictly read-only):
> - `cangjie-runtime` (`wt_007_rt_int/stdlib/libs/std/**` & `wt_007_rt_int/runtime/src/**`, commit `e44ffc818f`)
> - `cjcj` (`wt_007_int/packages/codegen/**` & `wt_007_int/llvm_passes/**`, commit `beb14b7902`)
> - Companion Blueprints: [`DESIGN.md`](./DESIGN.md) (`@rt-arch`, `#371`/`#380`/`#384`) · [`COMPILER_PREREQS.md`](./COMPILER_PREREQS.md) (`@rt-compiler-hooks`, `#383`/`#386`)
> - Immediate Wave 4 Consumer: `@opt-stdlib-zero-ffi` (`wt_008_opt_stdlib` / `feat/008-opt-stdlib`)

---

## 0 · Executive Summary & Verified FFI Cost Model

Across all **31** top-level `std.*` packages (**512** `.cj` files and **59** C/C++ native glue files under `stdlib/libs/std/**/native/`), `std.*` crosses into C/C++ across **two distinct ABI surfaces**:

1. **Explicit `foreign func` Surface**:
   - **429** `foreign func` declarations (**374** unique C symbols; **0** `foreign var` declarations; **267** `foreign` blocks/statements):
     - **241** ordinary (`"cj2c"`) declarations routed through **`CJ_MCC_C2NStub` / `CJ_MCC_C2NStubNoFP`** (`CJRuntimeLowering.cpp:1592-1620`, `runtime/src/arch/x86_64_linux/C2NStub.S:16-292`).
     - **188** `@FastNative` declarations (`"gc-leaf-function"`, direct C-ABI PLT call, skipping `C2NStub`).
   - **587** direct in-package `foreign func` call sites + **299** `LibC.*` (`malloc`/`free`/`mallocCString`) wrapper call sites + **106** `acquireArrayRawData`/`acquireRawData` (`CJ_MCC_AcquireRawData`) array-pinning sites.
2. **Hidden `@Intrinsic -> CJ_MCC_* / CJ_MRT_*` Runtime Surface**:
   - **317** `@Intrinsic` declarations across `std.*`, which split cleanly into:
     - **166** **True Zero-FFI LLVM IR Intrinsics** (lowered inline to `icmp`/`fcmp`, `bitcast`, `ptrtoint`, `getelementptr`, `load`/`store`, `cmpxchg`/`atomicrmw`, `llvm.{sin,cos,exp,log,sqrt,fabs,floor,ceil,trunc,round,pow,powi}`, `sadd.with.overflow`, and `vectorCompare32`/`vectorIndexByte32` SIMD).
     - **151** **Hidden Bucket-B C++ Runtime Calls** (`std.reflect` 87, `std.core` 40, `std.runtime` 14, `std.interop` 4, `std.sync` 4, `std.unittest` 2) mapped in `IRBuilderIntrinsic.cj:16-199` and `CJRuntimeLowering.cpp:94-174` to `CJ_MCC_*` / `CJ_MRT_*` C++ entrypoints (crossing **72** C2R assembly trampolines in `CalleeSavedStub.S:229-309`).

### Verified 4-Tier Call-Boundary Cost Model (`x86_64_linux`)

| Boundary Tier | Codegen / Assembly Path | Per-Call Overhead (x86_64) | Secondary Penalties |
|---|---|---|---|
| **Tier 1: Ordinary `foreign func` (`cj2c`)** (241 decls) | `CJ_MCC_C2NStub` / `CJ_MCC_C2NStubNoFP` (`C2NStub.S:16-292`) | **~65–95 cycles (~20–30 ns)**: 240 B frame (`8*30`), spills 5 callee-saved + 7 arg GPRs (+ 8 XMM `movapd` = 128 B when FP present), calls `CJ_CJThreadStackGuardGet`, `MRT_C2N_Enter@PLT` (atomic `EnterSaferegion`), indirect `callq *%r12`, `MRT_C2N_Leave@PLT` (atomic `LeaveSaferegion` + safepoint poll + pending-exception check) | Blocks CHIR & LLVM optimization completely; often paired with `CJ_MCC_AcquireRawData` pinning or off-heap `malloc`/`free`. |
| **Tier 2: `@Intrinsic -> CJ_MCC_*` C2R Stub** (151 decls) | `CalleeSavedStub.S:229-309` (72 C2R wrappers) -> `CompilerCalls.cpp` | **~22–38 cycles (~7–12 ns)**: 64 B frame, spills `%r15..%rbx`, calls `MCC_*`, calls `MRT_GetThreadLocalData@PLT` on return to restore `%r15` | Emits GC statepoint map when `SafepointCapable = true` (`CJRuntimeLowering.cpp:94-174`); opaque to CJO/ThinLTO inlining. |
| **Tier 3: `@FastNative foreign func`** (188 decls) | Direct C-ABI `call sym@PLT` (`"gc-leaf-function"`) | **~6–12 cycles (~2–4 ns)** bare call; **~45–75 cycles (~14–24 ns)** when paired with `acquireArrayRawData` + `releaseArrayRawData` (`CompilerCalls.cpp:1223-1260`) | Clobbers all caller-saved registers; blocks CHIR `@Frozen` constant-folding, BCE, SROA, and loop vectorization; pins ZGC pages during array borrow. |
| **Tier 4: Zero-FFI Pure Cangjie / `@RuntimeFn`** (Target) | Inline CHIR/LLVM IR on `RawArray<Byte>` `addrspace(1)` or Stage-C `@RuntimeFn` (`DESIGN.md` §3, `COMPILER_PREREQS.md` §4) | **0 FFI cycles** (0–2 cycles after inlining; 1 instruction for `bitCast` / `bswap`) | 100% ZGC loop-safepoint relocation-safe (`PlaceSafepoints.cpp:1660-1675`); full `--local-mode-api` & `wasm32-{wasi,wasip2,js}` parity. |

### 4-Bucket Grand Totals Across `stdlib/libs/std/**`

| Bucket | Category Definition | `foreign func` Decls | Unique C Symbols | Direct `foreign` Call Sites | Additional Hidden Surface | Immediate / Staged Owner |
|---|---|---:|---:|---:|---|---|
| **Bucket A** | **Immediate Zero-FFI Pure Cangjie + LLVM Intrinsics** (`String`/UTF-8/memcmp/memcpy/strlen, float bitcast hash, int/float format & parse, `bswap`/endian, `powi`/math, atomic slot array, ring buffer) | **101** (23.5%) | **81** | **188** | Eliminates **~48** `CJ_MCC_AcquireRawData`/`ReleaseRawData` pairs + C `malloc`/`free` + **5 entire C-FFI libraries** (`binary`, `collection.concurrent`, `convert`, `io`, `math`) | **Immediate (`@opt-stdlib-zero-ffi`)** + LLVM math intrinsics |
| **Bucket B** | **C++ Runtime Wrapper -> Direct Pure-Cangjie `cjcj-runtime` Call** (`CJ_MCC_*`, `CJ_MRT_*`, `TypeInfo`/reflect, `GC`/`WeakRef`, `Mutex`/`Monitor`, `CJThread` spawn/sleep/AIO sock, `FiniCJRuntime`, SanCov fuzzer state) | **72** (16.8%) | **69** | **100** | **+151 `@Intrinsic` decls** lowering to `CJ_MCC_*` / `CJ_MRT_*` + `spawn` (`CJ_MCC_NewCJThread`) | **`cjcj-runtime` Stages A–C** (`rt_obj`, `rt_zgc`, `rt_sched`, `rt_api`) |
| **Bucket C** | **Direct OS Syscall / Thin `libc` Only — No C++ Glue** (`open`/`read`/`write`/`stat`/`lseek`/`mkdir`, `fork`/`exec`/`waitpid`, `clock_gettime`, `getentropy`, `getenv`, `getaddrinfo`, `ioctl`, raw `malloc`/`free`) | **223** (52.0%) | **191** | **258** | **+299 `LibC.*` calls** (`malloc`/`free`/`mallocCString`) marshaling C buffers/strings | **`rt_sys` / `@FastNative` thin OS bindings** (retire `securec` & C struct-marshaling glue) |
| **Bucket D** | **External C / C++ Libraries** (`libpcre2-8` in `std.regex`, `libcangjie-ast-support`+`flatbuffers` in `std.ast`; plus `libboundscheck` in C glue & legacy `zlib`/`openssl` CMake hooks) | **33** (7.7%) | **33** | **41** | `libpcre2-8`, `libcangjie-ast-support`, `libboundscheck` (`stdlib/third_party/`) | Pure-Cangjie Thompson NFA/DFA (`std.regex`), `cjcj::parse` (`std.ast`), delete `securec` |
| **TOTAL** | **100% of `stdlib/libs/std/**` accounted for (0 residual)** | **429** | **374** | **587** | **317 `@Intrinsic` (166 LLVM + 151 Bucket B)** | — |

---

## 1 · Per-Package C-FFI Census & `CJ_CORE_*` / `CJ_MRT_*` / `CJ_MCC_*` Inventory

### 1.1 Master Alignment Table Across All 31 `std.*` Packages

Legend (`AGENTS.md` §四 `explore` alignment): **✅ Zero-FFI Today** (0 `foreign func`, 0 runtime-call `@Intrinsic`) · **⚠ Eliminable C/C++ FFI** (has Bucket A immediate wins and/or Bucket B `cjcj-runtime` wrappers, or thin Bucket C glue) · **⛔ External C/C++ Library Dependency** (Bucket D).  
*(The 18 brief-enumerated packages appear first in exact brief order, followed by the remaining 13 `std.*` packages so the `stdlib/libs/std/**` sum is 100% closed.)*

| # | Package (`stdlib/libs/std/<pkg>`) | Status | `foreign` Decls | `@FastNative` / `C2NStub` | Bucket Split (`A / B / C / D`) | Direct FFI Calls | `LibC.*` Calls | `@Intrinsic` (`LLVM / RT-B`) | Primary C/C++ Target Surface |
|---:|---|---|---:|---|---:|---:|---:|---|---|

| 1 | **`std.core`** | ⚠ | 40 | 39 / 1 | `27 / 5 / 8 / 0` | 96 | 19 | `102 / 40` | `core/native/{string*,math,print,endian,atexit,wyhash,SIMD_support}.c` + `CompilerCalls.cpp` + `CjScheduler.cpp` |
| 2 | **`std.collection`** | ⚠ | 4 | 4 / 0 | `4 / 0 / 0 / 0` | 12 | 1 | `0 / 0` | `collection/concurrent/native/array_blocking_queue_ffi.c` (core `collection/*` is 0-FFI!) |
| 3 | **`std.io`** | ⚠ | 8 | 8 / 0 | `8 / 0 / 0 / 0` | 5 | 1 | `0 / 0` | `core/native/string*.c` + `libc` (`memcpy`, `strlen`); 2 dead decls in `io/byte_buffer.cj:12-21` |
| 4 | **`std.sync`** | ⚠ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `9 / 4` | 0 `foreign`; 9 LLVM atomic intrinsics + 4 `CJ_MCC_*` waitqueue/monitor intrinsics (+9 via `core/reference_sync.cj`) |
| 5 | **`std.math`** | ⚠ | 31 | 31 / 0 | `31 / 0 / 0 / 0` | 46 | 0 | `16 / 0` | `math/native/math.c` (30 `libm` 1-liners) + `core/native/math.c:13` (`CJ_CORE_FastPowerDoubleInt64`); `math/numeric` is 0-FFI |
| 6 | **`std.time`** | ⚠ | 9 | 5 / 4 | `0 / 0 / 9 / 0` | 16 | 18 | `0 / 0` | `time/native/{time,time_common,timezone}.c` (`clock_gettime`, `localtime_r`, TZif file read) |
| 7 | **`std.fs`** | ⚠ | 47 | 1 / 46 | `1 / 0 / 46 / 0` | 50 | 77 | `0 / 0` | `fs/native/file_system_{unix,win}.c` (46 POSIX/Win32 FS wrappers) + `libc` `memcpy` |
| 8 | **`std.net`** | ⚠ | 54 | 1 / 53 | `5 / 34 / 15 / 0` | 91 | 28 | `0 / 0` | `runtime/src/CJThread/src/aio/sock/` (34 `CJ_MRT_Sock*`/`CJ_Sock*`) + `net/native/{socket_buffer,utils,net_wasi*}.c` |
| 9 | **`std.crypto`** | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — pure-Cangjie `Digest` & `BlockCipher` interfaces (`crypto/digest/cryptolib.cj`, `crypto/cipher/cipher.cj`) |
| 10 | **`std.regex`** | ⛔ | 17 | 11 / 6 | `0 / 0 / 0 / 17` | 17 | 2 | `1 / 0` | `regex/native/regex_match.c` -> external **`libpcre2-8`** (`stdlib/third_party/cmake/Pcre2.cmake`) |
| 11 | **`std.sort`** | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — 100% pure-Cangjie PDQSort + RadixSort + TimSort (`sort/*.cj`) |
| 12 | **`std.unicode`** | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — 100% pure-Cangjie Unicode 13.0 tables (`unicode/unicode_extension.cj`; indirect `String` calls) |
| 13 | **`std.convert`** | ⚠ | 4 | 4 / 0 | `4 / 0 / 0 / 0` | 3 | 3 | `0 / 0` | `convert/native/{string,floatparse}.c` (`snprintf_s`, `strtod_l`); Eisel-Lemire fast path already pure Cangjie |
| 14 | **`std.binary`** | ⚠ | 3 | 3 / 0 | `3 / 0 / 0 / 0` | 3 | 0 | `0 / 0` | `core/native/endian.c:88-113` (`CJ_Bswap64/32/16`) — 100% Bucket A -> becomes **✅ Zero-FFI** immediately |
| 15 | **`std.runtime`** | ⚠ | 9 | 1 / 8 | `0 / 6 / 3 / 0` | 9 | 4 | `2 / 14` | `CompilerCalls.cpp` (3 `CJ_MCC_*` foreign + 14 `CJ_MCC_*` intrinsics) + `CJThread` trace (3) + `runtime_ffi.c` (3) |
| 16 | **`std.env`** | ⚠ | 34 | 18 / 16 | `4 / 2 / 28 / 0` | 33 | 14 | `0 / 0` | `env/native/{console_write,env_wasm}.c` + `process/native/process_ffi_*.c` + `CjScheduler.cpp` + `CangjieRuntimeApi.cpp` |
| 17 | **`std.process`** | ⚠ | 43 | 4 / 39 | `2 / 2 / 39 / 0` | 62 | 31 | `0 / 0` | `process/native/process_ffi_{unix,win,wasi}.c` + `process_impl_{linux,macos}.c` + `CangjieRuntimeApi.cpp` |
| 18 | **`std.console`** | ⚠ | 9 | 5 / 4 | `4 / 0 / 5 / 0` | 10 | 2 | `0 / 0` | `core/native/{string,console_read}.c` + `env/native/console_write.c` + `libc` `memcpy` |
| 19 | `std.argopt` | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — pure-Cangjie CLI flag parser |
| 20 | `std.ast` | ⛔ | 17 | 0 / 17 | `1 / 0 / 0 / 16` | 25 | 48 | `0 / 0` | `ast/native/ast_api.cpp` -> external **`libcangjie-ast-support`** C++ frontend + `flatbuffers` (+1 Bucket A float fmt) |
| 21 | `std.concurrent` | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — pure-Cangjie `ThreadLocal` / futures |
| 22 | `std.database` | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — pure-Cangjie `std.database.sql` interfaces & value types |
| 23 | `std.deriving` | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | **0 FFI** — pure-Cangjie macro deriving library |
| 24 | `std.interop` | ⚠ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 4` | 0 `foreign`; 4 `@Intrinsic` -> `CJ_MCC_{GetExportedRef,RemoveExportedRef,CrossAccessBarrier,CreateExportHandle}` |
| 25 | `std.objectpool` | ⚠ | 1 | 1 / 0 | `0 / 1 / 0 / 0` | 2 | 0 | `0 / 0` | `objectpool/native/objectpool_ffi.c:14` (`CJ_Gettid` calling `syscall(SYS_gettid)` per `get()`/`put()`!) |
| 26 | `std.overflow` | ✅ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `36 / 0` | **0 FFI** — 36 `@Intrinsic`s all lowered to pure LLVM overflow/saturating arithmetic (`OverflowDispatcher.cj`) |
| 27 | `std.posix` | ⚠ | 57 | 48 / 9 | `0 / 0 / 57 / 0` | 67 | 36 | `0 / 0` | `posix/native/{native,file_dirc,sys}.c` + direct `libc` POSIX syscalls |
| 28 | `std.random` | ⚠ | 2 | 1 / 1 | `0 / 0 / 2 / 0` | 2 | 0 | `0 / 0` | `random/native/random.c` (`clock_gettime` on native, `getentropy` on WASI; PRNG core is pure Cangjie) |
| 29 | `std.ref` | ⚠ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 0 | `0 / 0` | 0 own `foreign`/`@Intrinsic`; extends `std.core.Reference` (`MCC_NewWeakRefObject` at `CompilerCalls.cpp:138`) |
| 30 | `std.reflect` | ⚠ | 0 | 0 / 0 | `0 / 0 / 0 / 0` | 0 | 9 | `0 / 87` | 0 `foreign`; **87 `@Intrinsic`s** in `reflect/intrinsic_cjnative.cj` -> all 87 call `CJ_MCC_*` in `CompilerCalls.cpp` |
| 31 | `std.unittest` | ⚠ | 40 | 3 / 37 | `7 / 22 / 11 / 0` | 38 | 6 | `0 / 2` | `unittest/native/{coverage_impl,cpu_counters,terminal_ansi,terminal_size}.c` + `fs` + `core/native/string.c` |
| — | **TOTAL (31 packages)** | — | **429** | **188 / 241** | **`101 / 72 / 223 / 33`** | **587** | **299** | **`166 / 151` (317)** | — |

### 1.2 `CJ_CORE_*` / `CJ_MRT_*` / `CJ_MCC_*` Symbol Census Across `stdlib/libs/std/**`

1. **`CJ_CORE_*` (25 explicit `foreign func` symbols across 29 declarations + 2 pure-Cangjie runtime callbacks `CJ_CORE_{Add,Exec}AtexitCallback*`)**:
   - **Bucket A (21 symbols / 25 decls, 61 direct calls)**: `CJ_CORE_Float64ToHash` (`core/native.cj:12`, 3 calls), `CJ_CORE_Float32ToHash` (`core/native.cj:15`, 6 calls), `CJ_CORE_Wyhash` (`core/native.cj:18`, **0 calls — dead**), `CJ_CORE_StringMemcmp` (`core/native.cj:68`, 3 calls), `CJ_CORE_StringSize` (`core/native.cj:71`, 1 call), `CJ_CORE_Float64ToCPointer` (`core/native.cj:74` [0 calls in `core`], `io/string_writer.cj:43` [1 call], `unittest/common/json_write_buffer.cj:30` [1 call]), `CJ_CORE_IndexOfString` (`core/native.cj:80` [2 calls], `io/byte_buffer.cj:15` [**0 calls — dead**]), `CJ_CORE_LastIndexOfString` (`core/native.cj:84`, 1 call), `CJ_CORE_CountString` (`core/native.cj:88`, 1 call), `CJ_CORE_CountAndIndexString` (`core/native.cj:91`, 4 calls), `CJ_CORE_CanUseSIMD` (`core/native.cj:95`, 1 call), `CJ_CORE_IndexOfByte` (`core/string.cj:20` [1 call], `io/byte_buffer.cj:12` [**0 calls — dead**]), `CJ_CORE_CountOfByte` (`core/string.cj:23`, 1 call), `CJ_CORE_FastPowerDoubleInt64` (`math/native.cj:12`, 1 call), `CJ_CORE_AtExitCallbackListLock` (`core/atexit.cj:15`, 2 calls), `CJ_CORE_AtExitCallbackListUnlook` (`core/atexit.cj:18`, 3 calls), `CJ_CORE_PrintBool` (`core/native.cj:29`, 2 calls), `CJ_CORE_PrintChar` (`core/native.cj:32`, 3 calls), `CJ_CORE_PrintFloat` (`core/native.cj:35`, 6 calls), `CJ_CORE_PrintSigned` (`core/native.cj:38`, 8 calls), `CJ_CORE_PrintUnsigned` (`core/native.cj:41`, 8 calls). *(Note: `CJ_CORE_AddAtexitCallback` and `CJ_CORE_ExecAtexitCallbacks` at `core/atexit.cj:39,53` are pure-Cangjie functions, not `foreign`!)*
   - **Bucket C (4 symbols / 4 decls, 8 direct calls)**: `CJ_CORE_PrintUTF8` (`core/native.cj:23`, 4 calls), `CJ_CORE_ErrorPrintUTF8` (`core/native.cj:26`, 2 calls), `CJ_CORE_PrintOomHint` (`core/future.cj:24`, 1 call), `CJ_CORE_Abort` (`core/native.cj:108`, 1 call).
2. **`CJ_MRT_*` (34 explicit `foreign func` symbols across 36 declarations, 44 direct calls + 2 `CFunc` callback passes + 2 compiler-lowered `@Intrinsic`s — 100% Bucket B)**:
   - **Command-line & Thread Introspection (5 symbols / 7 decls, 8 calls)**: `CJ_MRT_GetCommandLineArgs` (`core/native.cj:99` [1 call], `env/env_wasm.cj:16` [2 calls], `process/native.cj:296` [1 call]), `CJ_MRT_SetCJThreadName` (`core/thread.cj:28`, 1 call), `CJ_MRT_GetCJThreadId` (`core/thread.cj:31`, 1 call), `CJ_MRT_GetCurrentCJThread` (`core/thread.cj:34`, 1 call), `CJ_MRT_GetCJThreadState` (`core/thread.cj:37`, 1 call).
   - **M:N CJThread Non-Blocking Socket AIO (`std.net`, 29 symbols / 29 decls in `net/socket_ffi_cjnative.cj:16-141`, 36 direct calls + 2 `CFunc` callback passes)**: `CJ_MRT_TcpsockInit`, `CJ_MRT_UdpsockInit`, `CJ_MRT_RawsockInit`, `CJ_MRT_DomainsockInit`, `CJ_MRT_SockCreate`, `CJ_MRT_SockBind`, `CJ_MRT_SockAccept`, `CJ_MRT_SockAcceptTimeout`, `CJ_MRT_SockConnect`, `CJ_MRT_SockConnectTimeout`, `CJ_MRT_SockDisconnect`, `CJ_MRT_SockClose`, `CJ_MRT_SockShutdown`, `CJ_MRT_SockSend` (0 direct `.cj` calls; called by `socket_buffer.c:201`), `CJ_MRT_SockSendTimeout` (0 direct `.cj` calls; called by `socket_buffer.c:203`), `CJ_MRT_SockSendNonBlock`, `CJ_MRT_SockRecv` (0 direct `.cj` calls; called by `socket_buffer.c:153`), `CJ_MRT_SockRecvTimeout` (0 direct `.cj` calls; called by `socket_buffer.c:155`), `CJ_MRT_SockRecvNonBlock`, `CJ_MRT_SockRecvfromTimeout` (0 direct `.cj` calls; called by `socket_buffer.c:178`), `CJ_MRT_SockWaitRecv`, `CJ_MRT_SockWaitRecvTimeout`, `CJ_MRT_SockWaitSend`, `CJ_MRT_SockWaitSendTimeout`, `CJ_MRT_SockListen`, `CJ_MRT_SockSendtoNonBlock`, `CJ_MRT_SockRecvfromNonBlock`, `CJ_MRT_SockLocalAddrGet` (passed as `CFunc` at `net/socket_ffi_cjnative.cj:74`), `CJ_MRT_SockPeerAddrGet` (passed as `CFunc` at `net/socket_ffi_cjnative.cj:81`). *(Note: `CJ_MRT_TCP_SOCK_INIT` et al. at `net/socket_ffi_cjnative.cj:29-31` are Cangjie `let` initializer constants.)*
   - **`@Intrinsic`-Lowered `CJ_MRT_*` (2 symbols)**: `CJ_MRT_Sleep` (`core/sleep.cj:20` `intrinsicSleep` -> `IRBuilderIntrinsic.cj:38`), `CJ_MRT_PreInitializePackage` (`CJRuntimeLowering.cpp:128`).
3. **`CJ_MCC_*` (3 explicit `foreign func` symbols, 3 direct calls + 148 `@Intrinsic`-lowered declarations + compiler-emitted `spawn`/alloc/barrier/EH hooks — 100% Bucket B)**:
   - **Explicit `foreign func` in `std.runtime` (3 symbols / 3 decls, 3 calls)**: `CJ_MCC_GetAllocatedLocalObjectSize` (`runtime/runtime_memoryInfo.cj:27`, 1 call at `:40`), `CJ_MCC_AddSignalHandler` (`runtime/runtime_signal.cj:167`, 1 call at `:125`), `CJ_MCC_RemoveSignalHandler` (`runtime/runtime_signal.cj:170`, 1 call at `:149`).
   - **Hidden `@Intrinsic -> CJ_MCC_*` in `std.*` (148 of the 151 Bucket-B `@Intrinsic` decls)**:
     - `std.reflect` (**87 decls** in `reflect/intrinsic_cjnative.cj:15-284` -> `IRBuilderIntrinsic.cj:40-126` `CJ_MCC_IsInterface`..`CJ_MCC_GetEnumConstructorInfoFromAny`);
     - `std.core` (**35 `CJ_MCC_*` decls**: `acquireRawData`/`releaseRawData` [4], `rawArrayAllocate*`/`arrayClone`/`intrinsicBuiltInCopyTo` [8], `fillInStackTrace`/`decodeStackTrace`/`canonicalizeStringBacking` [3], `exclusiveScopeImpl`/`getExtern`/`setExtern` [3], `future*` [4], `mutex*`/`monitor*` [9], `isThreadObjectInited`/`getThreadObject`/`setThreadObject`/`dump*Thread*Info` [5] — plus 4 `reference*` hooks & 1 `CJ_MRT_Sleep` = 40 Bucket-B intrinsics);
     - `std.runtime` (**14 decls** in `runtime/runtime_{gc,memoryInfo,processorInfo,threadInfo}.cj` -> `CJRuntimeLowering.cpp:95-150` `CJ_MCC_InvokeGC`, `CJ_MCC_GetGCCount/TimeUs/FreedSize`, `CJ_MCC_SetGCThreshold`, `CJ_MCC_Get{Max,Allocated,Real}HeapSize`, `CJ_MCC_DumpCJHeapData`, `CJ_MCC_{Start,Stop}CpuProfiling`, `CJ_MCC_Get{CJ,BlockingCJ,Native}ThreadNumber`);
     - `std.interop` (**4 decls** in `interop/interop.cj:12-21` -> `CJRuntimeLowering.cpp:158-161` `CJ_MCC_{GetExportedRef,RemoveExportedRef,CrossAccessBarrier,CreateExportHandle}`);
     - `std.sync` (**4 decls** in `sync/native.cj:13-23` -> `IRBuilderIntrinsic.cj:30,35-37` `CJ_MCC_MultiConditionMonitor{Wait,Notify,NotifyAll}`, `CJ_MCC_WaitQueueInit`);
     - Plus compiler-lowered `spawn` (`IRBuilderIntrinsic.cj:13-14,871` -> `CJ_MCC_NewCJThread` / `CJ_MCC_NewCJThreadNoReturn`) and `WeakRef` allocation (`CompilerCalls.cpp:138` `CJ_MCC_NewWeakRefObject`).

---

### 1.3 Complete `file:line` Inventory of All 429 `foreign func` Declarations

Every single `foreign func` declaration in `stdlib/libs/std/**` is listed below with its exact declaration `file:line`, ABI mode (`@FastNative` vs `C2NStub`), in-package call sites, C/C++ implementation `file:line`, and Bucket (`A` / `B` / `C` / `D`).


#### `std.core` (40 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `core/atexit.cj:15` | `CJ_CORE_AtExitCallbackListLock` | `@FastNative` | **2**: `core/atexit.cj:40`, `core/atexit.cj:54` | `stdlib/libs/std/core/native/atexit.c:22` | **A** |
| `core/atexit.cj:18` | `CJ_CORE_AtExitCallbackListUnlook` | `@FastNative` | **3**: `core/atexit.cj:46`, `core/atexit.cj:56`, `core/atexit.cj:78` | `stdlib/libs/std/core/native/atexit.c:27` | **A** |
| `core/c_string_resource.cj:12` | `strcmp` | `@FastNative` | **2**: `core/c_string_resource.cj:113`, `core/c_string_resource.cj:186` | libc `strcmp` | **A** |
| `core/c_string_resource.cj:15` | `strncmp` | `@FastNative` | **1**: `core/c_string_resource.cj:100` | libc `strncmp` | **A** |
| `core/c_string_resource.cj:18` | `strcasecmp` | `@FastNative` | **1**: `core/c_string_resource.cj:126` | libc `strcasecmp` | **A** |
| `core/endian.cj:37` | `CJ_PlatformEndian` | `@FastNative` | **1**: `core/endian.cj:24` | `stdlib/libs/std/core/native/endian.c:73` | **A** |
| `core/future.cj:24` | `CJ_CORE_PrintOomHint` | `@FastNative` | **1**: `core/future.cj:161` | `stdlib/libs/std/core/native/print.c:188` | **C** |
| `core/libc.cj:18` | `malloc` | `@FastNative` | **1**: `core/libc.cj:47` | libc `malloc` | **C** |
| `core/libc.cj:21` | `free` | `@FastNative` | **1**: `core/libc.cj:34` | libc `free` | **C** |
| `core/native.cj:12` | `CJ_CORE_Float64ToHash` | `@FastNative` | **3**: `core/hashable.cj:402`, `core/hashable.cj:411`, `core/hashable.cj:420` | `stdlib/libs/std/core/native/math.c:102` | **A** |
| `core/native.cj:15` | `CJ_CORE_Float32ToHash` | `@FastNative` | **6**: `core/hashable.cj:548`, `core/hashable.cj:557`, `core/hashable.cj:566`, `core/hashable.cj:695` (+2) | `stdlib/libs/std/core/native/math.c:107` | **A** |
| `core/native.cj:18` | `CJ_CORE_Wyhash` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/core/native/wyhash.c:68` | **A** |
| `core/native.cj:23` | `CJ_CORE_PrintUTF8` | `@FastNative` | **4**: `core/print.cj:15`, `core/print.cj:28`, `core/print.cj:47`, `core/print.cj:60` | `stdlib/libs/std/core/native/print.c:78` | **C** |
| `core/native.cj:26` | `CJ_CORE_ErrorPrintUTF8` | `@FastNative` | **2**: `core/print.cj:74`, `core/print.cj:88` | `stdlib/libs/std/core/native/print.c:99` | **C** |
| `core/native.cj:29` | `CJ_CORE_PrintBool` | `@FastNative` | **2**: `core/print.cj:163`, `core/print.cj:168` | `stdlib/libs/std/core/native/print.c:120` | **A** |
| `core/native.cj:32` | `CJ_CORE_PrintChar` | `@FastNative` | **3**: `core/print.cj:39`, `core/print.cj:173`, `core/print.cj:178` | `stdlib/libs/std/core/native/print.c:135` | **A** |
| `core/native.cj:35` | `CJ_CORE_PrintFloat` | `@FastNative` | **6**: `core/print.cj:183`, `core/print.cj:188`, `core/print.cj:193`, `core/print.cj:198` (+2) | `stdlib/libs/std/core/native/print.c:172` | **A** |
| `core/native.cj:38` | `CJ_CORE_PrintSigned` | `@FastNative` | **8**: `core/print.cj:213`, `core/print.cj:218`, `core/print.cj:223`, `core/print.cj:228` (+4) | `stdlib/libs/std/core/native/print.c:150` | **A** |
| `core/native.cj:41` | `CJ_CORE_PrintUnsigned` | `@FastNative` | **8**: `core/print.cj:233`, `core/print.cj:238`, `core/print.cj:243`, `core/print.cj:248` (+4) | `stdlib/libs/std/core/native/print.c:161` | **A** |
| `core/native.cj:43` | `CJ_CONSOLE_Readline` | `C2NStub` | **1**: `core/print.cj:128` | `stdlib/libs/std/core/native/console_read.c:223` | **C** |
| `core/native.cj:46` | `CJ_CONSOLE_ClearstdInerr` | `@FastNative` | **1**: `core/print.cj:130` | `stdlib/libs/std/core/native/console_read.c:234` | **C** |
| `core/native.cj:49` | `memcpy` | `@FastNative` | **4**: `core/native.cj:59`, `core/string_builder.cj:609`, `core/string_builder.cj:883`, `core/string_builder.cj:941` | libc `memcpy` | **A** |
| `core/native.cj:65` | `strlen` | `@FastNative` | **11**: `core/c_string_resource.cj:28`, `core/c_string_resource.cj:38`, `core/c_string_resource.cj:56`, `core/c_string_resource.cj:77` (+7) | libc `strlen` | **A** |
| `core/native.cj:68` | `CJ_CORE_StringMemcmp` | `@FastNative` | **3**: `core/c_string_resource.cj:82`, `core/string.cj:1918`, `core/string.cj:1978` | `stdlib/libs/std/core/native/string.c:110` | **A** |
| `core/native.cj:71` | `CJ_CORE_StringSize` | `@FastNative` | **1**: `core/string.cj:3579` | `stdlib/libs/std/core/native/string.c:261` | **A** |
| `core/native.cj:74` | `CJ_CORE_Float64ToCPointer` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/core/native/string.c:37` | **A** |
| `core/native.cj:77` | `CJ_BUFFER_Float64ToCPointer` | `@FastNative` | **3**: `core/string_builder.cj:603`, `core/string_builder.cj:877`, `core/string_builder.cj:935` | `stdlib/libs/std/core/native/string.c:97` | **A** |
| `core/native.cj:80` | `CJ_CORE_IndexOfString` | `@FastNative` | **2**: `core/string.cj:997`, `core/string.cj:3232` | `stdlib/libs/std/core/native/string.c:118` | **A** |
| `core/native.cj:84` | `CJ_CORE_LastIndexOfString` | `@FastNative` | **1**: `core/string.cj:3230` | `stdlib/libs/std/core/native/string.c:120` | **A** |
| `core/native.cj:88` | `CJ_CORE_CountString` | `@FastNative` | **1**: `core/string.cj:1088` | `stdlib/libs/std/core/native/string.c:171` | **A** |
| `core/native.cj:91` | `CJ_CORE_CountAndIndexString` | `@FastNative` | **4**: `core/string.cj:1522`, `core/string.cj:3263`, `core/string_common.cj:668`, `core/string_common.cj:707` | `stdlib/libs/std/core/native/string.c:123` | **A** |
| `core/native.cj:95` | `CJ_CORE_CanUseSIMD` | `@FastNative` | **1**: `core/string.cj:32` | `stdlib/libs/std/core/native/SIMD_support.c:14` | **A** |
| `core/native.cj:99` | `CJ_MRT_GetCommandLineArgs` | `@FastNative` (`@When[backend == "cjnative"]`) | **1**: `core/main_args.cj:14` | runtime/src/CjScheduler.cpp:1004 (Wasm: CjWasmRuntime.c:1231) | **B** |
| `core/native.cj:108` | `CJ_CORE_Abort` | `@FastNative` | **1**: `core/thread_common.cj:47` | `stdlib/libs/std/core/native/atexit.c:33` | **C** |
| `core/string.cj:20` | `CJ_CORE_IndexOfByte` | `@FastNative` | **1**: `core/string.cj:884` | `stdlib/libs/std/core/native/string_strstr.c:111` | **A** |
| `core/string.cj:23` | `CJ_CORE_CountOfByte` | `@FastNative` | **1**: `core/string.cj:1082` | `stdlib/libs/std/core/native/string_strstr.c:135` | **A** |
| `core/thread.cj:28` | `CJ_MRT_SetCJThreadName` | `@FastNative` | **1**: `core/thread.cj:354` | runtime/src/Sync/CommonAlias.h:29 -> CjScheduler.cpp (Wasm: CjWasmThreads.c:296) | **B** |
| `core/thread.cj:31` | `CJ_MRT_GetCJThreadId` | `@FastNative` | **1**: `core/thread.cj:219` | runtime/src/Sync/CommonAlias.h:31 -> CjScheduler.cpp (Wasm: CjWasmThreads.c:271) | **B** |
| `core/thread.cj:34` | `CJ_MRT_GetCurrentCJThread` | `@FastNative` | **1**: `core/thread.cj:290` | runtime/src/Sync/CommonAlias.h:33 -> CjScheduler.cpp (Wasm: CjWasmThreads.c:270) | **B** |
| `core/thread.cj:37` | `CJ_MRT_GetCJThreadState` | `@FastNative` | **1**: `core/thread.cj:406` | runtime/src/Sync/CommonAlias.h:32 -> CjScheduler.cpp (Wasm: CjWasmThreads.c:287) | **B** |

#### `std.collection` (4 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `collection/concurrent/array_blocking_queue.cj:20` | `CjStdSyncStateInit` | `@FastNative` | **2**: `collection/concurrent/array_blocking_queue.cj:75`, `collection/concurrent/array_blocking_queue.cj:95` | `stdlib/libs/std/collection/concurrent/native/array_blocking_queue_ffi.c:20` | **A** |
| `collection/concurrent/array_blocking_queue.cj:23` | `CjStdSyncStateLoad` | `@FastNative` | **3**: `collection/concurrent/array_blocking_queue.cj:313`, `collection/concurrent/array_blocking_queue.cj:355`, `collection/concurrent/array_blocking_queue.cj:412` | `stdlib/libs/std/collection/concurrent/native/array_blocking_queue_ffi.c:33` | **A** |
| `collection/concurrent/array_blocking_queue.cj:26` | `CjStdSyncStateStore` | `@FastNative` | **5**: `collection/concurrent/array_blocking_queue.cj:321`, `collection/concurrent/array_blocking_queue.cj:324`, `collection/concurrent/array_blocking_queue.cj:364`, `collection/concurrent/array_blocking_queue.cj:427` (+1) | `stdlib/libs/std/collection/concurrent/native/array_blocking_queue_ffi.c:39` | **A** |
| `collection/concurrent/array_blocking_queue.cj:29` | `CjStdSyncStateCas` | `@FastNative` | **2**: `collection/concurrent/array_blocking_queue.cj:318`, `collection/concurrent/array_blocking_queue.cj:420` | `stdlib/libs/std/collection/concurrent/native/array_blocking_queue_ffi.c:45` | **A** |

#### `std.io` (8 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `io/byte_buffer.cj:12` | `CJ_CORE_IndexOfByte` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/core/native/string_strstr.c:111` | **A** |
| `io/byte_buffer.cj:15` | `CJ_CORE_IndexOfString` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/core/native/string.c:118` | **A** |
| `io/string_writer.cj:18` | `memcpy` | `@FastNative` | **1**: `io/string_writer.cj:28` | libc `memcpy` | **A** |
| `io/string_writer.cj:34` | `CJ_BUFFER_Int64ToCPointer` | `@FastNative` | **1**: `io/string_writer.cj:108` | `stdlib/libs/std/core/native/string.c:53` | **A** |
| `io/string_writer.cj:37` | `CJ_BUFFER_UInt64ToCPointer` | `@FastNative` | **1**: `io/string_writer.cj:146` | `stdlib/libs/std/core/native/string.c:77` | **A** |
| `io/string_writer.cj:40` | `CJ_BUFFER_Float64ToCPointer` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/core/native/string.c:97` | **A** |
| `io/string_writer.cj:43` | `CJ_CORE_Float64ToCPointer` | `@FastNative` | **1**: `io/string_writer.cj:165` | `stdlib/libs/std/core/native/string.c:37` | **A** |
| `io/string_writer.cj:46` | `strlen` | `@FastNative` | **1**: `io/string_writer.cj:169` | libc `strlen` | **A** |

#### `std.math` (31 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `math/native.cj:12` | `CJ_CORE_FastPowerDoubleInt64` | `@FastNative` | **1**: `math/math_funcs_cjnative.cj:745` | `stdlib/libs/std/core/native/math.c:13` | **A** |
| `math/native.cj:20` | `CJ_MATH_Tan` | `@FastNative` | **2**: `math/math_funcs.cj:241`, `math/math_funcs.cj:265` | `stdlib/libs/std/math/native/math.c:11` | **A** |
| `math/native.cj:23` | `CJ_MATH_Tanf` | `@FastNative` | **1**: `math/math_funcs.cj:253` | `stdlib/libs/std/math/native/math.c:16` | **A** |
| `math/native.cj:26` | `CJ_MATH_Asin` | `@FastNative` | **2**: `math/math_funcs.cj:282`, `math/math_funcs.cj:316` | `stdlib/libs/std/math/native/math.c:21` | **A** |
| `math/native.cj:29` | `CJ_MATH_Asinf` | `@FastNative` | **1**: `math/math_funcs.cj:299` | `stdlib/libs/std/math/native/math.c:26` | **A** |
| `math/native.cj:32` | `CJ_MATH_Acos` | `@FastNative` | **2**: `math/math_funcs.cj:333`, `math/math_funcs.cj:367` | `stdlib/libs/std/math/native/math.c:31` | **A** |
| `math/native.cj:35` | `CJ_MATH_Acosf` | `@FastNative` | **1**: `math/math_funcs.cj:350` | `stdlib/libs/std/math/native/math.c:36` | **A** |
| `math/native.cj:38` | `CJ_MATH_Atan` | `@FastNative` | **2**: `math/math_funcs.cj:379`, `math/math_funcs.cj:403` | `stdlib/libs/std/math/native/math.c:41` | **A** |
| `math/native.cj:41` | `CJ_MATH_Atanf` | `@FastNative` | **1**: `math/math_funcs.cj:391` | `stdlib/libs/std/math/native/math.c:46` | **A** |
| `math/native.cj:44` | `CJ_MATH_Atan2` | `@FastNative` | **2**: `math/math_funcs.cj:2287`, `math/math_funcs.cj:2305` | `stdlib/libs/std/math/native/math.c:51` | **A** |
| `math/native.cj:47` | `CJ_MATH_Atan2f` | `@FastNative` | **1**: `math/math_funcs.cj:2296` | `stdlib/libs/std/math/native/math.c:56` | **A** |
| `math/native.cj:50` | `CJ_MATH_Sinh` | `@FastNative` | **2**: `math/math_funcs.cj:420`, `math/math_funcs.cj:450` | `stdlib/libs/std/math/native/math.c:61` | **A** |
| `math/native.cj:53` | `CJ_MATH_Sinhf` | `@FastNative` | **1**: `math/math_funcs.cj:435` | `stdlib/libs/std/math/native/math.c:66` | **A** |
| `math/native.cj:56` | `CJ_MATH_Cosh` | `@FastNative` | **3**: `math/math_funcs.cj:465`, `math/math_funcs.cj:480`, `math/math_funcs.cj:495` | `stdlib/libs/std/math/native/math.c:71` | **A** |
| `math/native.cj:59` | `CJ_MATH_Coshf` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/math/native/math.c:76` | **A** |
| `math/native.cj:62` | `CJ_MATH_Tanh` | `@FastNative` | **2**: `math/math_funcs.cj:510`, `math/math_funcs.cj:540` | `stdlib/libs/std/math/native/math.c:81` | **A** |
| `math/native.cj:65` | `CJ_MATH_Tanhf` | `@FastNative` | **1**: `math/math_funcs.cj:525` | `stdlib/libs/std/math/native/math.c:86` | **A** |
| `math/native.cj:68` | `CJ_MATH_Asinh` | `@FastNative` | **2**: `math/math_funcs.cj:555`, `math/math_funcs.cj:585` | `stdlib/libs/std/math/native/math.c:91` | **A** |
| `math/native.cj:71` | `CJ_MATH_Asinhf` | `@FastNative` | **1**: `math/math_funcs.cj:570` | `stdlib/libs/std/math/native/math.c:96` | **A** |
| `math/native.cj:74` | `CJ_MATH_Acosh` | `@FastNative` | **2**: `math/math_funcs.cj:602`, `math/math_funcs.cj:636` | `stdlib/libs/std/math/native/math.c:101` | **A** |
| `math/native.cj:77` | `CJ_MATH_Acoshf` | `@FastNative` | **1**: `math/math_funcs.cj:619` | `stdlib/libs/std/math/native/math.c:106` | **A** |
| `math/native.cj:80` | `CJ_MATH_Atanh` | `@FastNative` | **2**: `math/math_funcs.cj:653`, `math/math_funcs.cj:687` | `stdlib/libs/std/math/native/math.c:111` | **A** |
| `math/native.cj:83` | `CJ_MATH_Atanhf` | `@FastNative` | **1**: `math/math_funcs.cj:670` | `stdlib/libs/std/math/native/math.c:116` | **A** |
| `math/native.cj:86` | `CJ_MATH_Cbrt` | `@FastNative` | **2**: `math/math_funcs.cj:33`, `math/math_funcs.cj:71` | `stdlib/libs/std/math/native/math.c:121` | **A** |
| `math/native.cj:89` | `CJ_MATH_Cbrtf` | `@FastNative` | **1**: `math/math_funcs.cj:52` | `stdlib/libs/std/math/native/math.c:126` | **A** |
| `math/native.cj:92` | `CJ_MATH_Tgamma` | `@FastNative` | **2**: `math/math_funcs.cj:164`, `math/math_funcs.cj:188` | `stdlib/libs/std/math/native/math.c:131` | **A** |
| `math/native.cj:95` | `CJ_MATH_Tgammaf` | `@FastNative` | **1**: `math/math_funcs.cj:176` | `stdlib/libs/std/math/native/math.c:136` | **A** |
| `math/native.cj:98` | `CJ_MATH_Erf` | `@FastNative` | **2**: `math/math_funcs.cj:201`, `math/math_funcs.cj:227` | `stdlib/libs/std/math/native/math.c:141` | **A** |
| `math/native.cj:101` | `CJ_MATH_Erff` | `@FastNative` | **1**: `math/math_funcs.cj:214` | `stdlib/libs/std/math/native/math.c:146` | **A** |
| `math/native.cj:104` | `CJ_MATH_Fmod` | `@FastNative` | **2**: `math/math_funcs.cj:2321`, `math/math_funcs.cj:2353` | `stdlib/libs/std/math/native/math.c:151` | **A** |
| `math/native.cj:107` | `CJ_MATH_Fmodf` | `@FastNative` | **1**: `math/math_funcs.cj:2337` | `stdlib/libs/std/math/native/math.c:156` | **A** |

#### `std.time` (9 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `time/timezone.cj:43` | `CJ_TIME_GetEnvVariable` | `@FastNative` | **5**: `time/timezone.cj:256`, `time/timezone_platform.cj:72`, `time/timezone_platform.cj:76`, `time/timezone_platform.cj:97` (+1) | `stdlib/libs/std/time/native/time.c:56` | **C** |
| `time/timezone_platform.cj:23` | `CJ_TIME_GetLocalTimeOffset` | `@FastNative` | **1**: `time/timezone_platform.cj:145` | `stdlib/libs/std/time/native/time.c:62` | **C** |
| `time/timezone_platform.cj:27` | `CJ_TIME_GetRealPath` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `time/timezone_platform.cj:120` | `stdlib/libs/std/time/native/time.c:79` | **C** |
| `time/timezone_platform.cj:29` | `CJ_TIME_GetLocalTimeZoneProperty` | `C2NStub` (`@When[os != "Windows"]`) | **2**: `time/timezone_platform.cj:54`, `time/timezone_platform.cj:152` | `stdlib/libs/std/time/native/time.c:67` | **C** |
| `time/timezone_platform.cj:30` | `CJ_TIME_GetTzDataById` | `C2NStub` | **1**: `time/timezone_platform.cj:41` | `stdlib/libs/std/time/native/time.c:72` | **C** |
| `time/utils_cjnative.cj:25` | `CJ_TIME_Now` | `@FastNative` | **1**: `time/utils_cjnative.cj:38` | `stdlib/libs/std/time/native/time.c:18` | **C** |
| `time/utils_cjnative.cj:28` | `CJ_TIME_MonotonicNow` | `@FastNative` | **1**: `time/utils_cjnative.cj:46` | `stdlib/libs/std/time/native/time.c:35` | **C** |
| `time/zone_info_read.cj:21` | `CJ_TIME_GetFileSize` | `C2NStub` | **3**: `time/timezone.cj:297`, `time/timezone.cj:308`, `time/zone_info_read.cj:57` | `stdlib/libs/std/time/native/time.c:85` | **C** |
| `time/zone_info_read.cj:23` | `CJ_TIME_ReadAllBytesFromFile` | `C2NStub` | **1**: `time/zone_info_read.cj:67` | `stdlib/libs/std/time/native/time.c:92` | **C** |

#### `std.fs` (47 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `fs/file.cj:23` | `memcpy` | `@FastNative` | **10**: `fs/file.cj:32`, `fs/file.cj:793`, `fs/file.cj:807`, `fs/file.cj:821` (+6) | libc `memcpy` | **A** |
| `fs/native.cj:19` | `CJ_FS_NormalizePath` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:241` | **C** |
| `fs/native.cj:20` | `CJ_FS_NormalizePathInto` | `C2NStub` | **2**: `fs/path.cj:487`, `fs/path.cj:510` | `stdlib/libs/std/fs/native/file_system_unix.c:222` | **C** |
| `fs/native.cj:23` | `CJ_FS_PathSize` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:78` | **C** |
| `fs/native.cj:24` | `CJ_FS_GetCreationTime` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:99` | **C** |
| `fs/native.cj:25` | `CJ_FS_GetLastAccessTime` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:109` | **C** |
| `fs/native.cj:26` | `CJ_FS_GetLastModificationTime` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:119` | **C** |
| `fs/native.cj:28` | `CJ_FS_IsReadOnly` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:334` | **C** |
| `fs/native.cj:30` | `CJ_FS_CanRead` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:316` | **C** |
| `fs/native.cj:31` | `CJ_FS_CanWrite` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:344` | **C** |
| `fs/native.cj:32` | `CJ_FS_CanExecute` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:325` | **C** |
| `fs/native.cj:34` | `CJ_FS_SetExecutable` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:353` | **C** |
| `fs/native.cj:35` | `CJ_FS_SetReadable` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:367` | **C** |
| `fs/native.cj:36` | `CJ_FS_SetWritable` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:381` | **C** |
| `fs/native.cj:39` | `CJ_FS_ISDirEmpty` | `C2NStub` | **1**: `fs/directory.cj:86` | `stdlib/libs/std/fs/native/file_system_unix.c:395` | **C** |
| `fs/native.cj:40` | `CJ_FS_DirCreate` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:477` | **C** |
| `fs/native.cj:41` | `CJ_FS_DirCreateRecursive` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:459` | **C** |
| `fs/native.cj:42` | `CJ_FS_CreateTempDir` | `C2NStub` | **1**: `fs/directory.cj:69` | `stdlib/libs/std/fs/native/file_system_unix.c:833` | **C** |
| `fs/native.cj:43` | `CJ_FS_CopyREF` | `C2NStub` | **1**: `fs/directory.cj:190` | `stdlib/libs/std/fs/native/file_system_unix.c:1032` | **C** |
| `fs/native.cj:44` | `CJ_FS_CopySTREAM` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:1037` | **C** |
| `fs/native.cj:45` | `CJ_FS_CopyLink` | `C2NStub` | **1**: `fs/directory.cj:241` | `stdlib/libs/std/fs/native/file_system_unix.c:844` | **C** |
| `fs/native.cj:46` | `CJ_FS_GetDirHandleAndFirstFile` | `C2NStub` | **1**: `fs/directory.cj:126` | `stdlib/libs/std/fs/native/file_system_unix.c:423` | **C** |
| `fs/native.cj:47` | `CJ_FS_ReadDirHandle` | `C2NStub` | **1**: `fs/directory.cj:139` | `stdlib/libs/std/fs/native/file_system_unix.c:436` | **C** |
| `fs/native.cj:48` | `CJ_FS_CloseDirHandle` | `C2NStub` | **1**: `fs/directory.cj:145` | `stdlib/libs/std/fs/native/file_system_unix.c:452` | **C** |
| `fs/native.cj:51` | `CJ_FS_OpenFile` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:1154` | **C** |
| `fs/native.cj:52` | `CJ_FS_OpenFileInto` | `C2NStub` | **2**: `fs/file.cj:658`, `fs/file.cj:692` | `stdlib/libs/std/fs/native/file_system_unix.c:1092` | **C** |
| `fs/native.cj:53` | `CJ_FS_Seek` | `C2NStub` | **2**: `fs/file.cj:357`, `fs/file.cj:374` | `stdlib/libs/std/fs/native/file_system_unix.c:1066` | **C** |
| `fs/native.cj:54` | `CJ_FS_CloseFile` | `C2NStub` | **4**: `fs/file.cj:109`, `fs/file.cj:117`, `fs/file.cj:421`, `fs/file.cj:435` | `stdlib/libs/std/fs/native/file_system_unix.c:1165` | **C** |
| `fs/native.cj:55` | `CJ_FS_GetFileSize` | `C2NStub` | **2**: `fs/file.cj:715`, `fs/file.cj:725` | `stdlib/libs/std/fs/native/file_system_unix.c:1046` | **C** |
| `fs/native.cj:56` | `CJ_FS_FileRead` | `C2NStub` | **8**: `fs/file.cj:790`, `fs/file.cj:804`, `fs/file.cj:818`, `fs/file.cj:845` (+4) | `stdlib/libs/std/fs/native/file_system_unix.c:1174` | **C** |
| `fs/native.cj:57` | `CJ_FS_FileWrite` | `C2NStub` | **4**: `fs/file.cj:938`, `fs/file.cj:952`, `fs/file.cj:966`, `fs/file.cj:1007` | `stdlib/libs/std/fs/native/file_system_unix.c:1179` | **C** |
| `fs/native.cj:58` | `CJ_FS_Truncate` | `C2NStub` | **1**: `fs/file.cj:261` | `stdlib/libs/std/fs/native/file_system_unix.c:1380` | **C** |
| `fs/native.cj:60` | `CJ_FS_CreateTempFile` | `C2NStub` | **1**: `fs/file.cj:492` | `stdlib/libs/std/fs/native/file_system_unix.c:1307` | **C** |
| `fs/native.cj:63` | `CJ_FS_IsLink` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:136` | **C** |
| `fs/native.cj:64` | `CJ_FS_IsFile` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:146` | **C** |
| `fs/native.cj:65` | `CJ_FS_IsDir` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:156` | **C** |
| `fs/native.cj:67` | `CJ_FS_IsFileORLinkToFile` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:258` | **C** |
| `fs/native.cj:68` | `CJ_FS_IsDirORLinkToFDir` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:268` | **C** |
| `fs/native.cj:70` | `CJ_FS_Exists` | `C2NStub` | **2**: `fs/common.cj:141`, `fs/common.cj:153` | `stdlib/libs/std/fs/native/file_system_unix.c:129` | **C** |
| `fs/native.cj:71` | `CJ_FS_Remove` | `C2NStub` | **1**: `fs/common.cj:105` | `stdlib/libs/std/fs/native/file_system_unix.c:1319` | **C** |
| `fs/native.cj:72` | `CJ_FS_Rename` | `C2NStub` | **1**: `fs/common.cj:182` | `stdlib/libs/std/fs/native/file_system_unix.c:1296` | **C** |
| `fs/native.cj:74` | `CJ_FS_ErrnoGet` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system.h:150` | **C** |
| `fs/native.cj:75` | `CJ_FS_FormatMessage` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_win.c:1483` | **C** |
| `fs/native.cj:76` | `CJ_FS_ErrmesGet` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/fs/native/file_system_unix.c:1078` | **C** |
| `fs/native.cj:78` | `CJ_FS_Link` | `C2NStub` | **1**: `fs/hardlink.cj:27` | `stdlib/libs/std/fs/native/file_system_unix.c:169` | **C** |
| `fs/native.cj:79` | `CJ_FS_SymLink` | `C2NStub` | **1**: `fs/symboliclink.cj:27` | `stdlib/libs/std/fs/native/file_system_unix.c:177` | **C** |
| `fs/native.cj:80` | `CJ_FS_ReadLink` | `C2NStub` | **1**: `fs/symboliclink.cj:66` | `stdlib/libs/std/fs/native/file_system_unix.c:189` | **C** |

#### `std.net` (54 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `net/dns.cj:63` | `CJ_SockWinInit` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `net/dns.cj:67` | runtime/src/CJThread/src/aio/sock/src/sock.cpp (schedule_rename.h:104) | **B** |
| `net/ip_address_ffi.cj:77` | `getaddrinfo` | `C2NStub` (`@When[!wasm32_wasi]`) | **1**: `net/dns.cj:100` | libc `getaddrinfo` | **C** |
| `net/ip_address_ffi.cj:80` | `freeaddrinfo` | `C2NStub` (`@When[!wasm32_wasi]`) | **1**: `net/dns.cj:134` | libc `freeaddrinfo` | **C** |
| `net/ip_address_ffi.cj:83` | `CJ_WasiGetAddrInfo` | `C2NStub` (`@When[wasm32_wasi]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/net/native/net_wasip2.c:673` | **C** |
| `net/ip_address_ffi.cj:87` | `CJ_WasiFreeAddrInfo` | `C2NStub` (`@When[wasm32_wasi]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/net/native/net_wasip2.c:620` | **C** |
| `net/ip_address_ffi.cj:95` | `CJ_SOCKET_GetAddrFromAddrinfo` | `C2NStub` (`@When[wasm32_wasi]`) | **1**: `net/dns.cj:112` | `stdlib/libs/std/net/native/utils.c:110` (WASI: `net_wasi.c:210`) | **C** |
| `net/socket_buffer.cj:22` | `CJ_SOCKET_BufferInit` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:756`, `net/socket_raw_cjnative.cj:579` | `stdlib/libs/std/net/native/socket_buffer.c:41` (WASI: `net_wasi.c:195`) | **A** |
| `net/socket_buffer.cj:24` | `CJ_SOCKET_BufferRead` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:605`, `net/socket_raw_cjnative.cj:754` | `stdlib/libs/std/net/native/socket_buffer.c:139` (WASI: `net_wasi.c:273`) | **C** |
| `net/socket_buffer.cj:27` | `CJ_SOCKET_BufferRecvFrom` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:647`, `net/socket_raw_cjnative.cj:725` | `stdlib/libs/std/net/native/socket_buffer.c:164` (WASI: `net_wasi.c:278`) | **C** |
| `net/socket_buffer.cj:30` | `CJ_SOCKET_BufferWrite` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:590`, `net/socket_raw_cjnative.cj:702` | `stdlib/libs/std/net/native/socket_buffer.c:187` (WASI: `net_wasi.c:284`) | **C** |
| `net/socket_buffer.cj:33` | `CJ_SOCKET_BufferSendto` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:705`, `net/socket_raw_cjnative.cj:659` | `stdlib/libs/std/net/native/socket_buffer.c:210` (WASI: `net_wasi.c:289`) | **C** |
| `net/socket_buffer.cj:36` | `CJ_SOCKET_BufferRCopy` | `C2NStub` | **4**: `net/socket_ffi_cjnative_impl.cj:616`, `net/socket_ffi_cjnative_impl.cj:665`, `net/socket_raw_cjnative.cj:746`, `net/socket_raw_cjnative.cj:765` | `stdlib/libs/std/net/native/socket_buffer.c:235` (WASI: `net_wasi.c:200`) | **A** |
| `net/socket_buffer.cj:38` | `CJ_SOCKET_BufferWCopy` | `C2NStub` | **4**: `net/socket_ffi_cjnative_impl.cj:570`, `net/socket_ffi_cjnative_impl.cj:692`, `net/socket_raw_cjnative.cj:644`, `net/socket_raw_cjnative.cj:684` | `stdlib/libs/std/net/native/socket_buffer.c:256` (WASI: `net_wasi.c:205`) | **A** |
| `net/socket_buffer.cj:40` | `CJ_SOCKET_BufferClose` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:724`, `net/socket_raw_cjnative.cj:784` | `stdlib/libs/std/net/native/socket_buffer.c:288` (WASI: `net_wasi.c:190`) | **A** |
| `net/socket_buffer.cj:42` | `CJ_SOCKET_BufferSetHandle` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:775` | `stdlib/libs/std/net/native/socket_buffer.c:97` | **A** |
| `net/socket_ffi.cj:264` | `CJ_SockErrnoGet` | `C2NStub` | **14**: `net/socket_ffi_cjnative.cj:66`, `net/socket_ffi_cjnative.cj:161`, `net/socket_ffi_cjnative_impl.cj:216`, `net/socket_ffi_cjnative_impl.cj:235` (+10) | runtime/src/CJThread/src/aio/sock/src/sock.cpp (schedule_rename.h:51; WASI: net_wasi.c:226) | **B** |
| `net/socket_ffi.cj:266` | `CJ_SockKeepAliveSet` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:304` | runtime/src/CJThread/src/aio/sock/src/sock.cpp (schedule_rename.h:75; WASI: net_wasi.c:231) | **B** |
| `net/socket_ffi.cj:268` | `CJ_SockOptionSet` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:233`, `net/socket_raw_cjnative.cj:311` | runtime/src/CJThread/src/aio/sock/src/sock.cpp (schedule_rename.h:85; WASI: net_wasi.c:236) | **B** |
| `net/socket_ffi.cj:270` | `CJ_SockOptionGet` | `C2NStub` | **3**: `net/socket_ffi_cjnative_impl.cj:211`, `net/socket_raw_cjnative.cj:330`, `net/socket_raw_cjnative.cj:798` | runtime/src/CJThread/src/aio/sock/src/sock.cpp (schedule_rename.h:86; WASI: net_wasi.c:268) | **B** |
| `net/socket_ffi.cj:278` | `CJ_SOCKET_GetErrMessage` | `C2NStub` | **1**: `net/socket_util.cj:62` | `stdlib/libs/std/net/native/utils.c:71` (Win: `:57`; WASI: `net_wasi.c:215`) | **C** |
| `net/socket_ffi.cj:280` | `CJ_GetOptionInt` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:251` | `stdlib/libs/std/net/native/utils.c:92` (WASI: `net_wasi.c:42`) | **C** |
| `net/socket_ffi.cj:282` | `CJ_SetOptionInt` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:272` | `stdlib/libs/std/net/native/utils.c:103` (WASI: `net_wasi.c:221`) | **C** |
| `net/socket_ffi.cj:284` | `CJ_RawAddressCreate` | `C2NStub` | **1**: `net/socket_ffi.cj:294` | `stdlib/libs/std/net/native/utils.c:115` (WASI: `net_wasi.c:26`) | **C** |
| `net/socket_ffi.cj:286` | `CJ_RawAddressLenGet` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/net/native/utils.c:131` (WASI: `net_wasi.c:185`) | **C** |
| `net/socket_ffi.cj:288` | `CJ_RawAddressDestroy` | `C2NStub` | **1**: `net/socket_ffi.cj:306` | `stdlib/libs/std/net/native/utils.c:136` (WASI: `net_wasi.c:176`) | **C** |
| `net/socket_ffi_cjnative.cj:16` | `CJ_MRT_TcpsockInit` | `C2NStub` | **1**: `net/socket_ffi_cjnative.cj:29` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:165`) | **B** |
| `net/socket_ffi_cjnative.cj:18` | `CJ_MRT_UdpsockInit` | `C2NStub` | **1**: `net/socket_ffi_cjnative.cj:30` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:171`) | **B** |
| `net/socket_ffi_cjnative.cj:20` | `CJ_MRT_RawsockInit` | `C2NStub` | **1**: `net/socket_ffi_cjnative.cj:31` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:54`) | **B** |
| `net/socket_ffi_cjnative.cj:23` | `CJ_MRT_DomainsockInit` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `net/socket_ffi_cjnative.cj:34` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:48`) | **B** |
| `net/socket_ffi_cjnative.cj:88` | `CJ_MRT_SockCreate` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:352`, `net/socket_raw_cjnative.cj:118` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:84`) | **B** |
| `net/socket_ffi_cjnative.cj:90` | `CJ_MRT_SockBind` | `C2NStub` | **3**: `net/socket_ffi_cjnative_impl.cj:114`, `net/socket_raw_cjnative.cj:370`, `net/socket_raw_cjnative.cj:588` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:69`) | **B** |
| `net/socket_ffi_cjnative.cj:92` | `CJ_MRT_SockAccept` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:141`, `net/socket_raw_cjnative.cj:183` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:59`) | **B** |
| `net/socket_ffi_cjnative.cj:94` | `CJ_MRT_SockAcceptTimeout` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:140`, `net/socket_raw_cjnative.cj:185` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:64`) | **B** |
| `net/socket_ffi_cjnative.cj:96` | `CJ_MRT_SockConnect` | `C2NStub` | **3**: `net/socket_ffi_cjnative_impl.cj:54`, `net/socket_raw_cjnative.cj:382`, `net/socket_raw_cjnative.cj:624` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:79`) | **B** |
| `net/socket_ffi_cjnative.cj:98` | `CJ_MRT_SockConnectTimeout` | `C2NStub` | **3**: `net/socket_ffi_cjnative_impl.cj:55`, `net/socket_raw_cjnative.cj:384`, `net/socket_raw_cjnative.cj:626` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:241`) | **B** |
| `net/socket_ffi_cjnative.cj:101` | `CJ_MRT_SockDisconnect` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:91` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:89`) | **B** |
| `net/socket_ffi_cjnative.cj:103` | `CJ_MRT_SockClose` | `C2NStub` | **5**: `net/socket_ffi_cjnative_impl.cj:522`, `net/socket_ffi_cjnative_impl.cj:633`, `net/socket_ffi_cjnative_impl.cj:736`, `net/socket_raw_cjnative.cj:560` (+1) | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:74`) | **B** |
| `net/socket_ffi_cjnative.cj:105` | `CJ_MRT_SockShutdown` | `C2NStub` | **1**: `net/socket_ffi_cjnative_impl.cj:175` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:139`) | **B** |
| `net/socket_ffi_cjnative.cj:107` | `CJ_MRT_SockSend` | `C2NStub` | **0** *(uncalled in `.cj`)* | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:124`) | **B** |
| `net/socket_ffi_cjnative.cj:109` | `CJ_MRT_SockSendTimeout` | `C2NStub` | **0** *(uncalled in `.cj`)* | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:134`) | **B** |
| `net/socket_ffi_cjnative.cj:112` | `CJ_MRT_SockSendNonBlock` | `@FastNative` | **2**: `net/socket_ffi_cjnative_impl.cj:402`, `net/socket_raw_cjnative.cj:443` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:129`) | **B** |
| `net/socket_ffi_cjnative.cj:114` | `CJ_MRT_SockRecv` | `C2NStub` | **0** *(uncalled in `.cj`)* | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:109`) | **B** |
| `net/socket_ffi_cjnative.cj:116` | `CJ_MRT_SockRecvTimeout` | `C2NStub` | **0** *(uncalled in `.cj`)* | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:119`) | **B** |
| `net/socket_ffi_cjnative.cj:118` | `CJ_MRT_SockRecvNonBlock` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:465`, `net/socket_raw_cjnative.cj:504` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:114`) | **B** |
| `net/socket_ffi_cjnative.cj:120` | `CJ_MRT_SockRecvfromTimeout` | `C2NStub` | **0** *(uncalled in `.cj`)* | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:246`) | **B** |
| `net/socket_ffi_cjnative.cj:123` | `CJ_MRT_SockWaitRecv` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:492`, `net/socket_raw_cjnative.cj:548` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:144`) | **B** |
| `net/socket_ffi_cjnative.cj:125` | `CJ_MRT_SockWaitRecvTimeout` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:494`, `net/socket_raw_cjnative.cj:550` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:149`) | **B** |
| `net/socket_ffi_cjnative.cj:127` | `CJ_MRT_SockWaitSend` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:431`, `net/socket_raw_cjnative.cj:528` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:154`) | **B** |
| `net/socket_ffi_cjnative.cj:129` | `CJ_MRT_SockWaitSendTimeout` | `C2NStub` | **2**: `net/socket_ffi_cjnative_impl.cj:433`, `net/socket_raw_cjnative.cj:530` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:159`) | **B** |
| `net/socket_ffi_cjnative.cj:131` | `CJ_MRT_SockListen` | `C2NStub` | **1**: `net/socket_raw_cjnative.cj:153` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:94`) | **B** |
| `net/socket_ffi_cjnative.cj:133` | `CJ_MRT_SockSendtoNonBlock` | `C2NStub` | **1**: `net/socket_raw_cjnative.cj:408` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:258`) | **B** |
| `net/socket_ffi_cjnative.cj:136` | `CJ_MRT_SockRecvfromNonBlock` | `C2NStub` | **1**: `net/socket_raw_cjnative.cj:475` | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:263`) | **B** |
| `net/socket_ffi_cjnative.cj:139` | `CJ_MRT_SockLocalAddrGet` | `C2NStub` | **1** (passed as `CFunc` at `net/socket_ffi_cjnative.cj:74`) | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:99`) | **B** |
| `net/socket_ffi_cjnative.cj:141` | `CJ_MRT_SockPeerAddrGet` | `C2NStub` | **1** (passed as `CFunc` at `net/socket_ffi_cjnative.cj:81`) | runtime/src/CJThread/src/aio/sock/ (`schedule_rename.h:55-143`; WASI: `stdlib/libs/std/net/native/net_wasi.c:104`) | **B** |

#### `std.regex` (17 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `regex/native.cj:37` | `CJ_REGEX_Compile` | `C2NStub` | **1**: `regex/regex.cj:227` | `stdlib/libs/std/regex/native/regex_match.c:490` | **D** |
| `regex/native.cj:40` | `CJ_REGEX_CreateMatchData` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/regex/native/regex_match.c:646` | **D** |
| `regex/native.cj:42` | `CJ_REGEX_Match` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/regex/native/regex_match.c:695` | **D** |
| `regex/native.cj:46` | `CJ_REGEX_GetOvector` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/regex/native/regex_match.c:763` | **D** |
| `regex/native.cj:49` | `CJ_REGEX_GetOvectorCount` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/regex/native/regex_match.c:768` | **D** |
| `regex/native.cj:52` | `CJ_REGEX_UsesLF` | `@FastNative` | **1**: `regex/regex.cj:83` | `stdlib/libs/std/regex/native/regex_match.c:773` | **D** |
| `regex/native.cj:55` | `CJ_REGEX_UsesUtf` | `@FastNative` | **1**: `regex/regex.cj:690` | `stdlib/libs/std/regex/native/regex_match.c:778` | **D** |
| `regex/native.cj:57` | `CJ_REGEX_MatchBatch` | `C2NStub` | **4**: `regex/regex.cj:481`, `regex/regex.cj:581`, `regex/regex.cj:609`, `regex/regex.cj:655` | `stdlib/libs/std/regex/native/regex_match.c:803` | **D** |
| `regex/native.cj:61` | `CJ_REGEX_GetErrorMsg` | `@FastNative` | **1**: `regex/regex.cj:234` | `stdlib/libs/std/regex/native/regex_match.c:845` | **D** |
| `regex/native.cj:64` | `CJ_REGEX_GetNameTableInfo` | `@FastNative` | **1**: `regex/regex.cj:308` | `stdlib/libs/std/regex/native/regex_match.c:882` | **D** |
| `regex/native.cj:67` | `CJ_REGEX_FreeCode` | `@FastNative` | **1**: `regex/regex.cj:258` | `stdlib/libs/std/regex/native/regex_match.c:406` | **D** |
| `regex/native.cj:70` | `CJ_REGEX_FreeMatchData` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/regex/native/regex_match.c:897` | **D** |
| `regex/native.cj:72` | `CJ_REGEX_Count` | `C2NStub` | **1**: `regex/regex.cj:440` | `stdlib/libs/std/regex/native/regex_match.c:902` | **D** |
| `regex/regex.cj:21` | `CJ_REGEX_TryCompileCached` | `@FastNative` | **1**: `regex/regex.cj:222` | `stdlib/libs/std/regex/native/regex_match.c:471` | **D** |
| `regex/regex.cj:24` | `CJ_REGEX_GetCaptureCount` | `@FastNative` | **1**: `regex/regex.cj:462` | `stdlib/libs/std/regex/native/regex_match.c:758` | **D** |
| `regex/regex.cj:26` | `CJ_REGEX_MatchSpan` | `C2NStub` | **2**: `regex/regex.cj:288`, `regex/regex.cj:377` | `stdlib/libs/std/regex/native/regex_match.c:706` | **D** |
| `regex/regex.cj:29` | `CJ_REGEX_MatchGroups` | `C2NStub` | **2**: `regex/regex.cj:391`, `regex/regex.cj:414` | `stdlib/libs/std/regex/native/regex_match.c:733` | **D** |

#### `std.convert` (4 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `convert/formattable.cj:18` | `CJ_FORMAT_Float64Formatter` | `@FastNative` | **1**: `convert/formattable.cj:1049` | `stdlib/libs/std/convert/native/string.c:34` | **A** |
| `convert/formattable.cj:21` | `CJ_FORMAT_Float64ToBuf` | `@FastNative` | **1**: `convert/formattable.cj:1110` | `stdlib/libs/std/convert/native/string.c:44` | **A** |
| `convert/parsable.cj:19` | `CJ_STRTOD` | `@FastNative` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/convert/native/floatparse.c:76` | **A** |
| `convert/parsable.cj:22` | `CJ_STRTOD_LEN` | `@FastNative` | **1**: `convert/parsable.cj:1346` | `stdlib/libs/std/convert/native/floatparse.c:48` | **A** |

#### `std.binary` (3 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `binary/binary.cj:451` | `CJ_Bswap64` | `@FastNative` | **1**: `binary/binary.cj:132` | `stdlib/libs/std/core/native/endian.c:88` | **A** |
| `binary/binary.cj:454` | `CJ_Bswap32` | `@FastNative` | **1**: `binary/binary.cj:194` | `stdlib/libs/std/core/native/endian.c:97` | **A** |
| `binary/binary.cj:457` | `CJ_Bswap16` | `@FastNative` | **1**: `binary/binary.cj:256` | `stdlib/libs/std/core/native/endian.c:106` | **A** |

#### `std.runtime` (9 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `runtime/runtime_memoryInfo.cj:15` | `CJ_Runtime_OpenFileForFd` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `runtime/runtime_memoryInfo.cj:177` | `stdlib/libs/std/runtime/native/runtime_ffi.c:69` | **C** |
| `runtime/runtime_memoryInfo.cj:18` | `CJ_Runtime_CloseFd` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `runtime/runtime_memoryInfo.cj:184` | `stdlib/libs/std/runtime/native/runtime_ffi.c:100` | **C** |
| `runtime/runtime_memoryInfo.cj:27` | `CJ_MCC_GetAllocatedLocalObjectSize` | `C2NStub` (`@When[backend == "cjnative" && local_mode_api == "on"]`) | **1**: `runtime/runtime_memoryInfo.cj:102` | runtime/src/CompilerCalls.cpp:3225 | **B** |
| `runtime/runtime_processorInfo.cj:28` | `CJ_OS_ProcessorCount` | `@FastNative` | **1**: `runtime/runtime_processorInfo.cj:51` | `stdlib/libs/std/runtime/native/runtime_ffi.c:24` | **C** |
| `runtime/runtime_signal.cj:167` | `CJ_MCC_AddSignalHandler` | `C2NStub` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **1**: `runtime/runtime_signal.cj:136` | runtime/src/CompilerCalls.cpp:822 | **B** |
| `runtime/runtime_signal.cj:170` | `CJ_MCC_RemoveSignalHandler` | `C2NStub` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **1**: `runtime/runtime_signal.cj:143` | runtime/src/CompilerCalls.cpp:837 | **B** |
| `runtime/runtime_trace.cj:39` | `CJ_ScheduleStartTrace` | `C2NStub` (`@When[backend == "cjnative" && (os == "Windows" \|\| os == "Linux")]`) | **1**: `runtime/runtime_trace.cj:78` | runtime/src/CJThread/src/runtime/schedule/src/schedule_trace.cpp (schedule_rename_part2.h) | **B** |
| `runtime/runtime_trace.cj:41` | `CJ_ScheduleStopTrace` | `C2NStub` (`@When[backend == "cjnative" && (os == "Windows" \|\| os == "Linux")]`) | **1**: `runtime/runtime_trace.cj:94` | runtime/src/CJThread/src/runtime/schedule/src/schedule_trace.cpp (schedule_rename_part2.h) | **B** |
| `runtime/runtime_trace.cj:43` | `CJ_ScheduleDumpTrace` | `C2NStub` (`@When[backend == "cjnative" && (os == "Windows" \|\| os == "Linux")]`) | **1**: `runtime/runtime_trace.cj:61` | runtime/src/CJThread/src/runtime/schedule/src/schedule_trace.cpp (schedule_rename_part2.h) | **B** |

#### `std.env` (34 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `env/console_writer.cj:23` | `CJ_CONSOLE_Write` | `C2NStub` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **3**: `env/console_writer.cj:272`, `env/console_writer.cj:276`, `env/console_writer.cj:287` | `stdlib/libs/std/env/native/console_write.c:52` | **C** |
| `env/console_writer.cj:26` | `CJ_CONSOLE_Write` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **3**: `env/console_writer.cj:272`, `env/console_writer.cj:276`, `env/console_writer.cj:287` | `stdlib/libs/std/env/native/console_write.c:52` | **C** |
| `env/console_writer.cj:28` | `CJ_CONSOLE_Flush` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/console_writer.cj:50` | `stdlib/libs/std/env/native/console_write.c:24` | **C** |
| `env/env_wasm.cj:16` | `CJ_MRT_GetCommandLineArgs` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **2**: `env/env_wasm.cj:29`, `env/env_wasm.cj:40` | runtime/src/CjScheduler.cpp:1004 (Wasm: CjWasmRuntime.c:1231) | **B** |
| `env/env_wasm.cj:17` | `CJ_ENV_GetEnv` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/env_wasm.cj:57` | `stdlib/libs/std/env/native/env_wasm.c:127` | **C** |
| `env/env_wasm.cj:18` | `CJ_ENV_SetEnv` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/env_wasm.cj:65` | `stdlib/libs/std/env/native/env_wasm.c:147` | **C** |
| `env/env_wasm.cj:19` | `CJ_ENV_RemoveEnv` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/env_wasm.cj:70` | `stdlib/libs/std/env/native/env_wasm.c:194` | **C** |
| `env/env_wasm.cj:20` | `CJ_ENV_GetAllEnv` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/env_wasm.cj:47` | `stdlib/libs/std/env/native/env_wasm.c:214` | **C** |
| `env/env_wasm.cj:21` | `CJ_ENV_Exit` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `env/env_wasm.cj:106` | `stdlib/libs/std/env/native/env_wasm.c:246` | **C** |
| `env/env_wasm.cj:25` | `CJ_ENV_GetCwd` | `C2NStub` (`@When[wasm32_wasi]`) | **1**: `env/env_wasm.cj:75` | `stdlib/libs/std/env/native/env_wasm.c:225` | **C** |
| `env/native.cj:13` | `exit` | `@FastNative` | **1**: `env/env.cj:406` | libc `exit` | **C** |
| `env/native.cj:16` | `CJ_BUFFER_Int64ToCPointer` | `@FastNative` | **1**: `env/console_writer.cj:207` | `stdlib/libs/std/core/native/string.c:53` | **A** |
| `env/native.cj:19` | `CJ_BUFFER_UInt64ToCPointer` | `@FastNative` | **1**: `env/console_writer.cj:223` | `stdlib/libs/std/core/native/string.c:77` | **A** |
| `env/native.cj:22` | `CJ_BUFFER_Float64ToCPointer` | `@FastNative` | **1**: `env/console_writer.cj:241` | `stdlib/libs/std/core/native/string.c:97` | **A** |
| `env/native.cj:24` | `CJ_CONSOLE_Readline` | `C2NStub` | **1**: `env/console_reader.cj:130` | `stdlib/libs/std/core/native/console_read.c:223` | **C** |
| `env/native.cj:27` | `CJ_CONSOLE_ClearstdInerr` | `@FastNative` | **1**: `env/console_reader.cj:132` | `stdlib/libs/std/core/native/console_read.c:234` | **C** |
| `env/native.cj:30` | `memcpy` | `@FastNative` | **1**: `env/native.cj:41` | libc `memcpy` | **A** |
| `env/native.cj:49` | `CJ_OS_GetCurrentPid` | `@FastNative` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **2**: `env/env.cj:30`, `env/env.cj:190` | `stdlib/libs/std/process/native/process_ffi_unix.c:919` | **C** |
| `env/native.cj:52` | `CJ_OS_GetProcessInfoByPid` | `@FastNative` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **1**: `env/env.cj:193` | `stdlib/libs/std/process/native/process_impl_linux.c:623` | **C** |
| `env/native.cj:55` | `CJ_OS_FreeProcessInfo` | `@FastNative` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **1**: `env/env.cj:203` | `stdlib/libs/std/process/native/process_impl_linux.c:545` | **C** |
| `env/native.cj:61` | `CJ_OS_GetEnvVal` | `@FastNative` (`@When[os == "Windows"]`) | **1**: `env/env.cj:307` | `stdlib/libs/std/process/native/process_ffi_win.c:1263` | **C** |
| `env/native.cj:64` | `CJ_OS_SetEnvEntry` | `@FastNative` (`@When[os == "Windows"]`) | **2**: `env/env.cj:344`, `env/env.cj:372` | `stdlib/libs/std/process/native/process_ffi_win.c:1247` | **C** |
| `env/native.cj:67` | `CJ_OS_GetStdHandle` | `@FastNative` (`@When[os == "Windows"]`) | **1**: `env/env.cj:399` | `stdlib/libs/std/process/native/process_ffi_win.c:1154` | **C** |
| `env/native.cj:70` | `CJ_OS_CloseFile` | `@FastNative` (`@When[os == "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:188` | **C** |
| `env/native.cj:72` | `CJ_OS_FileRead` | `C2NStub` (`@When[os == "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:163` | **C** |
| `env/native.cj:74` | `CJ_OS_FileWrite` | `C2NStub` (`@When[os == "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:171` | **C** |
| `env/native.cj:80` | `getenv` | `@FastNative` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **1**: `env/env.cj:321` | libc `getenv` | **C** |
| `env/native.cj:83` | `setenv` | `@FastNative` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **1**: `env/env.cj:332` | libc `setenv` | **C** |
| `env/native.cj:86` | `unsetenv` | `@FastNative` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **1**: `env/env.cj:361` | libc `unsetenv` | **C** |
| `env/native.cj:89` | `CJ_OS_CloseFile` | `@FastNative` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:188` | **C** |
| `env/native.cj:91` | `CJ_OS_FileRead` | `C2NStub` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:163` | **C** |
| `env/native.cj:93` | `CJ_OS_FileWrite` | `C2NStub` (`@When[(arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm") && os != "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_unix.c:171` | **C** |
| `env/native.cj:98` | `CJ_OS_HomeDir` | `@FastNative` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **2**: `env/env.cj:278`, `env/env.cj:289` | `stdlib/libs/std/process/native/process_ffi_unix.c:933` | **C** |
| `env/native.cj:101` | `FiniCJRuntime` | `C2NStub` (`@When[backend == "cjnative" && (arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm")]`) | **1**: `env/env.cj:405` | runtime/src/CangjieRuntimeApi.cpp:366 | **B** |

#### `std.process` (43 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `process/native.cj:22` | `CJ_OS_GetProcessHandle` | `C2NStub` | **2**: `process/process.cj:87`, `process/process.cj:271` | `stdlib/libs/std/process/native/process_impl_linux.c:559` | **C** |
| `process/native.cj:24` | `CJ_OS_CloseProcessHandle` | `C2NStub` | **2**: `process/process.cj:27`, `process/process.cj:720` | `stdlib/libs/std/process/native/process_impl_linux.c:564` | **C** |
| `process/native.cj:26` | `CJ_OS_GetProcessInfoByPid` | `C2NStub` | **4**: `process/process.cj:77`, `process/process.cj:263`, `process/process.cj:279`, `process/process.cj:1041` | `stdlib/libs/std/process/native/process_impl_linux.c:623` | **C** |
| `process/native.cj:28` | `CJ_OS_Terminate` | `C2NStub` | **2**: `process/current_process.cj:253`, `process/process.cj:330` | `stdlib/libs/std/process/native/process_ffi_unix.c:913` | **C** |
| `process/native.cj:30` | `CJ_OS_GetCurrentPid` | `C2NStub` | **1**: `process/process.cj:76` | `stdlib/libs/std/process/native/process_ffi_unix.c:919` | **C** |
| `process/native.cj:32` | `CJ_OS_FreeProcessInfo` | `C2NStub` | **5**: `process/process.cj:90`, `process/process.cj:274`, `process/process.cj:288`, `process/process.cj:735` (+1) | `stdlib/libs/std/process/native/process_impl_linux.c:545` | **C** |
| `process/native.cj:34` | `CJ_OS_FreeProcessRtnData` | `C2NStub` | **2**: `process/process.cj:736`, `process/process.cj:1053` | `stdlib/libs/std/process/native/process_ffi_unix.c:924` | **C** |
| `process/native.cj:36` | `CJ_OS_CreateProcessStartInfo` | `C2NStub` | **1**: `process/process.cj:1093` | `stdlib/libs/std/process/native/process_ffi_unix.c:134` | **C** |
| `process/native.cj:38` | `CJ_OS_FreeProcessStartInfo` | `C2NStub` | **2**: `process/process.cj:737`, `process/process.cj:933` | `stdlib/libs/std/process/native/process_ffi_unix.c:139` | **C** |
| `process/native.cj:40` | `CJ_OS_GetStartTimeFromUnixEpoch` | `C2NStub` | **2**: `process/process.cj:65`, `process/process.cj:388` | `stdlib/libs/std/process/native/process_impl_linux.c:483` | **C** |
| `process/native.cj:42` | `CJ_OS_GetUserTime` | `C2NStub` | **1**: `process/process.cj:137` | `stdlib/libs/std/process/native/process_impl_linux.c:517` | **C** |
| `process/native.cj:44` | `CJ_OS_GetSystemTime` | `C2NStub` | **1**: `process/process.cj:130` | `stdlib/libs/std/process/native/process_impl_linux.c:503` | **C** |
| `process/native.cj:46` | `CJ_OS_GetProcessAliveStatus` | `C2NStub` | **3**: `process/current_process.cj:249`, `process/process.cj:293`, `process/process.cj:327` | `stdlib/libs/std/process/native/process_impl_linux.c:536` | **C** |
| `process/native.cj:60` | `exit` | `@FastNative` | **1**: `process/current_process.cj:275` | libc `exit` | **C** |
| `process/native.cj:64` | `FiniCJRuntime` | `C2NStub` (`@When[backend == "cjnative"]`) | **1**: `process/current_process.cj:274` | runtime/src/CangjieRuntimeApi.cpp:366 | **B** |
| `process/native.cj:69` | `CJ_OS_StartProcess` | `C2NStub` (`@When[os != "Windows"]`) | **2**: `process/process.cj:680`, `process/process.cj:1032` | `stdlib/libs/std/process/native/process_ffi_unix.c:708` | **C** |
| `process/native.cj:71` | `CJ_OS_WaitSubProcessExit` | `C2NStub` (`@When[os != "Windows"]`) | **2**: `process/process.cj:1121`, `process/sub_process.cj:332` | `stdlib/libs/std/process/native/process_ffi_unix.c:835` | **C** |
| `process/native.cj:81` | `CJ_OS_WaitSubProcessExitNonBlocking` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/sub_process.cj:474` | `stdlib/libs/std/process/native/process_ffi_unix.c:888` | **C** |
| `process/native.cj:84` | `CJ_OS_CloseFile` | `C2NStub` (`@When[os != "Windows"]`) | **7**: `process/process.cj:710`, `process/process.cj:713`, `process/process.cj:716`, `process/process.cj:1108` (+3) | `stdlib/libs/std/process/native/process_ffi_unix.c:188` | **C** |
| `process/native.cj:86` | `CJ_OS_FileRead` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/process_stream.cj:191` | `stdlib/libs/std/process/native/process_ffi_unix.c:163` | **C** |
| `process/native.cj:88` | `CJ_OS_FileWrite` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/process_stream.cj:129` | `stdlib/libs/std/process/native/process_ffi_unix.c:171` | **C** |
| `process/native.cj:90` | `getenv` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/native.cj:247` | libc `getenv` | **C** |
| `process/native.cj:92` | `setenv` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/native.cj:258` | libc `setenv` | **C** |
| `process/native.cj:94` | `unsetenv` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `process/native.cj:277` | libc `unsetenv` | **C** |
| `process/native.cj:98` | `CJ_OS_GetStartTimeFromBoot` | `C2NStub` (`@When[os != "Windows" && os != "macOS" && os != "iOS"]`) | **1**: `process/process.cj:393` | `stdlib/libs/std/process/native/process_impl_linux.c:468` | **C** |
| `process/native.cj:142` | `CJ_OS_StartProcess` | `C2NStub` (`@When[os == "Windows"]`) | **2**: `process/process.cj:680`, `process/process.cj:1032` | `stdlib/libs/std/process/native/process_ffi_unix.c:708` | **C** |
| `process/native.cj:144` | `CJ_OS_GetProcessInfoByHandle` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process.cj:692` | `stdlib/libs/std/process/native/process_ffi_win.c:1063` | **C** |
| `process/native.cj:146` | `CJ_OS_WaitSubProcessExit` | `C2NStub` (`@When[os == "Windows"]`) | **2**: `process/process.cj:1121`, `process/sub_process.cj:332` | `stdlib/libs/std/process/native/process_ffi_unix.c:835` | **C** |
| `process/native.cj:159` | `CJ_OS_WaitSubProcessExitTimeout` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/sub_process.cj:361` | `stdlib/libs/std/process/native/process_ffi_win.c:870` | **C** |
| `process/native.cj:163` | `CJ_OS_GetSystemDirectory` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process.cj:455` | `stdlib/libs/std/process/native/process_ffi_win.c:1268` | **C** |
| `process/native.cj:165` | `CJ_OS_GetWindowsDirectory` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process.cj:467` | `stdlib/libs/std/process/native/process_ffi_win.c:1279` | **C** |
| `process/native.cj:167` | `CJ_OS_CloseFile` | `C2NStub` (`@When[os == "Windows"]`) | **7**: `process/process.cj:710`, `process/process.cj:713`, `process/process.cj:716`, `process/process.cj:1108` (+3) | `stdlib/libs/std/process/native/process_ffi_unix.c:188` | **C** |
| `process/native.cj:169` | `CJ_OS_FileRead` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process_stream.cj:191` | `stdlib/libs/std/process/native/process_ffi_unix.c:163` | **C** |
| `process/native.cj:171` | `CJ_OS_FileWrite` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process_stream.cj:129` | `stdlib/libs/std/process/native/process_ffi_unix.c:171` | **C** |
| `process/native.cj:173` | `CJ_OS_GetStdHandle` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process_utils.cj:33` | `stdlib/libs/std/process/native/process_ffi_win.c:1154` | **C** |
| `process/native.cj:175` | `CJ_OS_OpenFile` | `C2NStub` (`@When[os == "Windows"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/process/native/process_ffi_win.c:1206` | **C** |
| `process/native.cj:177` | `CJ_OS_GetNulFileHandle` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/process_utils.cj:60` | `stdlib/libs/std/process/native/process_ffi_win.c:1168` | **C** |
| `process/native.cj:179` | `CJ_OS_GetEnvVal` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `process/native.cj:230` | `stdlib/libs/std/process/native/process_ffi_win.c:1263` | **C** |
| `process/native.cj:181` | `CJ_OS_SetEnvEntry` | `C2NStub` (`@When[os == "Windows"]`) | **2**: `process/native.cj:270`, `process/native.cj:288` | `stdlib/libs/std/process/native/process_ffi_win.c:1247` | **C** |
| `process/native.cj:226` | `CJ_OS_HomeDir` | `C2NStub` | **2**: `process/current_process.cj:81`, `process/current_process.cj:94` | `stdlib/libs/std/process/native/process_ffi_unix.c:933` | **C** |
| `process/native.cj:296` | `CJ_MRT_GetCommandLineArgs` | `@FastNative` (`@When[backend == "cjnative"]`) | **1**: `process/current_process.cj:25` | runtime/src/CjScheduler.cpp:1004 (Wasm: CjWasmRuntime.c:1231) | **B** |
| `process/native.cj:299` | `strlen` | `@FastNative` | **1**: `process/current_process.cj:196` | libc `strlen` | **A** |
| `process/process_stream.cj:18` | `memcpy` | `@FastNative` | **1**: `process/process_stream.cj:27` | libc `memcpy` | **A** |

#### `std.console` (9 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `console/console.cj:18` | `CJ_BUFFER_Int64ToCPointer` | `@FastNative` | **1**: `console/console_writer.cj:205` | `stdlib/libs/std/core/native/string.c:53` | **A** |
| `console/console.cj:21` | `CJ_BUFFER_UInt64ToCPointer` | `@FastNative` | **1**: `console/console_writer.cj:221` | `stdlib/libs/std/core/native/string.c:77` | **A** |
| `console/console.cj:24` | `CJ_BUFFER_Float64ToCPointer` | `@FastNative` | **1**: `console/console_writer.cj:237` | `stdlib/libs/std/core/native/string.c:97` | **A** |
| `console/console_reader.cj:26` | `CJ_CONSOLE_Readline` | `C2NStub` | **1**: `console/console_reader.cj:161` | `stdlib/libs/std/core/native/console_read.c:223` | **C** |
| `console/console_reader.cj:29` | `CJ_CONSOLE_ClearstdInerr` | `@FastNative` | **1**: `console/console_reader.cj:163` | `stdlib/libs/std/core/native/console_read.c:234` | **C** |
| `console/console_reader.cj:32` | `memcpy` | `@FastNative` | **1**: `console/console_reader.cj:42` | libc `memcpy` | **A** |
| `console/console_writer.cj:23` | `CJ_CONSOLE_Write` | `C2NStub` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **3**: `console/console_writer.cj:266`, `console/console_writer.cj:270`, `console/console_writer.cj:281` | `stdlib/libs/std/env/native/console_write.c:52` | **C** |
| `console/console_writer.cj:26` | `CJ_CONSOLE_Write` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **3**: `console/console_writer.cj:266`, `console/console_writer.cj:270`, `console/console_writer.cj:281` | `stdlib/libs/std/env/native/console_write.c:52` | **C** |
| `console/console_writer.cj:28` | `CJ_CONSOLE_Flush` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `console/console_writer.cj:51` | `stdlib/libs/std/env/native/console_write.c:24` | **C** |

#### `std.ast` (17 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `ast/ffi.cj:19` | `CJ_AST_ParseExpr` | `C2NStub` | **2**: `ast/parse_expr.cj:18`, `ast/parse_expr.cj:39` | `stdlib/libs/std/ast/native/ast_api.cpp:360` | **D** |
| `ast/ffi.cj:21` | `CJ_AST_ParseDecl` | `C2NStub` | **2**: `ast/parse_decl.cj:38`, `ast/parse_decl.cj:66` | `stdlib/libs/std/ast/native/ast_api.cpp:540` | **D** |
| `ast/ffi.cj:23` | `CJ_AST_ParseReceiverDecl` | `C2NStub` | **1**: `ast/parse_decl.cj:62` | `stdlib/libs/std/ast/native/ast_api.cpp:552` | **D** |
| `ast/ffi.cj:25` | `CJ_AST_ParsePropMemberDecl` | `C2NStub` | **1**: `ast/parse_decl.cj:31` | `stdlib/libs/std/ast/native/ast_api.cpp:572` | **D** |
| `ast/ffi.cj:27` | `CJ_AST_ParsePrimaryConstructor` | `C2NStub` | **1**: `ast/parse_decl.cj:22` | `stdlib/libs/std/ast/native/ast_api.cpp:580` | **D** |
| `ast/ffi.cj:29` | `CJ_AST_ParsePattern` | `C2NStub` | **2**: `ast/parse_pattern.cj:18`, `ast/parse_pattern.cj:39` | `stdlib/libs/std/ast/native/ast_api.cpp:424` | **D** |
| `ast/ffi.cj:31` | `CJ_AST_ParseType` | `C2NStub` | **2**: `ast/parse_type.cj:18`, `ast/parse_type.cj:39` | `stdlib/libs/std/ast/native/ast_api.cpp:459` | **D** |
| `ast/ffi.cj:33` | `CJ_AST_ParseTopLevel` | `C2NStub` | **1**: `ast/parse_node.cj:92` | `stdlib/libs/std/ast/native/ast_api.cpp:588` | **D** |
| `ast/ffi.cj:35` | `CJ_AST_ParseAnnotationArguments` | `C2NStub` | **1**: `ast/parse_node.cj:785` | `stdlib/libs/std/ast/native/ast_api.cpp:403` | **D** |
| `ast/ffi.cj:37` | `CJ_AST_Lex` | `C2NStub` | **1**: `ast/ffi.cj:202` | `stdlib/libs/std/ast/native/ast_api.cpp:302` | **D** |
| `ast/ffi.cj:39` | `CJ_CheckParentContext` | `C2NStub` | **2**: `ast/ffi.cj:284`, `ast/ffi.cj:306` | `stdlib/libs/std/ast/native/ast_api.cpp:625` | **D** |
| `ast/ffi.cj:41` | `CJ_SetItemInfo` | `C2NStub` | **4**: `ast/ffi.cj:338`, `ast/ffi.cj:356`, `ast/ffi.cj:374`, `ast/ffi.cj:388` | `stdlib/libs/std/ast/native/ast_api.cpp:634` | **D** |
| `ast/ffi.cj:43` | `CJ_GetChildMessages` | `C2NStub` | **1**: `ast/ffi.cj:564` | `stdlib/libs/std/ast/native/ast_api.cpp:644` | **D** |
| `ast/ffi.cj:45` | `CJ_CheckAddSpace` | `C2NStub` | **1**: `ast/tokens.cj:283` | `stdlib/libs/std/ast/native/ast_api.cpp:653` | **D** |
| `ast/ffi.cj:47` | `CJ_AST_DiagReport` | `C2NStub` | **1**: `ast/diag_report.cj:57` | `stdlib/libs/std/ast/native/ast_api.cpp:677` | **D** |
| `ast/ffi.cj:50` | `CJ_GetMacroPosition` | `C2NStub` | **1**: `ast/position.cj:87` | `stdlib/libs/std/ast/native/ast_api.cpp:663` | **D** |
| `ast/ffi.cj:53` | `CJ_AST_Float64ToCPointer` | `C2NStub` | **1**: `ast/totokens.cj:105` | `stdlib/libs/std/ast/native/ast_api.cpp:711` | **A** |

#### `std.objectpool` (1 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `objectpool/objectpool.cj:14` | `CJ_Gettid` | `@FastNative` | **2**: `objectpool/objectpool.cj:34`, `objectpool/objectpool.cj:48` | `stdlib/libs/std/objectpool/native/objectpool_ffi.c:14` | **B** |

#### `std.posix` (57 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `posix/file_dir.cj:18` | `CJ_OS_GetOs` | `@FastNative` | **1**: `posix/file_dir.cj:825` | `stdlib/libs/std/posix/native/native.c:83` | **C** |
| `posix/native.cj:24` | `open` | `C2NStub` | **2**: `posix/file_dir.cj:305`, `posix/file_dir.cj:322` | libc `open` | **C** |
| `posix/native.cj:27` | `open64` | `C2NStub` (`@When[os != "Windows" && os != "macOS" && os != "iOS"]`) | **2**: `posix/file_dir.cj:342`, `posix/file_dir.cj:360` | libc `open64` | **C** |
| `posix/native.cj:45` | `openat` | `@FastNative` (`@When[os != "Windows"]`) | **2**: `posix/file_dir.cj:380`, `posix/file_dir.cj:399` | libc `openat` | **C** |
| `posix/native.cj:49` | `openat64` | `@FastNative` (`@When[os != "Windows" && os != "macOS" && os != "iOS"]`) | **2**: `posix/file_dir.cj:419`, `posix/file_dir.cj:438` | libc `openat64` | **C** |
| `posix/native.cj:64` | `creat` | `@FastNative` | **1**: `posix/file_dir.cj:454` | libc `creat` | **C** |
| `posix/native.cj:78` | `CJ_OS_Close` | `C2NStub` | **1**: `posix/file_dir.cj:469` | `stdlib/libs/std/posix/native/native.c:18` | **C** |
| `posix/native.cj:94` | `CJ_OS_Lseek` | `C2NStub` | **1**: `posix/file_dir.cj:490` | `stdlib/libs/std/posix/native/native.c:23` | **C** |
| `posix/native.cj:108` | `CJ_OS_Dup` | `@FastNative` | **1**: `posix/file_dir.cj:506` | `stdlib/libs/std/posix/native/native.c:28` | **C** |
| `posix/native.cj:123` | `CJ_OS_Dup2` | `@FastNative` | **1**: `posix/file_dir.cj:522` | `stdlib/libs/std/posix/native/native.c:33` | **C** |
| `posix/native.cj:138` | `CJ_OS_Read` | `C2NStub` | **1**: `posix/file_dir.cj:543` | `stdlib/libs/std/posix/native/native.c:38` | **C** |
| `posix/native.cj:155` | `CJ_OS_Pread` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:566` | `stdlib/libs/std/posix/native/native.c:71` | **C** |
| `posix/native.cj:171` | `CJ_OS_Write` | `C2NStub` | **1**: `posix/file_dir.cj:586` | `stdlib/libs/std/posix/native/native.c:43` | **C** |
| `posix/native.cj:188` | `CJ_OS_Pwrite` | `C2NStub` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:608` | `stdlib/libs/std/posix/native/native.c:76` | **C** |
| `posix/native.cj:192` | `CJ_OS_IsType` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:652` | `stdlib/libs/std/posix/native/file_dirc.c:40` | **C** |
| `posix/native.cj:195` | `CJ_OS_IsTypeFunc` | `@FastNative` (`@When[os != "Windows"]`) | **7**: `posix/file_dir.cj:674`, `posix/file_dir.cj:688`, `posix/file_dir.cj:702`, `posix/file_dir.cj:716` (+3) | `stdlib/libs/std/posix/native/file_dirc.c:63` | **C** |
| `posix/native.cj:211` | `access` | `@FastNative` | **1**: `posix/os_sys.cj:59` | libc `access` | **C** |
| `posix/native.cj:231` | `faccessat` | `@FastNative` | **1**: `posix/os_sys.cj:84` | libc `faccessat` | **C** |
| `posix/native.cj:245` | `CJ_OS_Umask` | `@FastNative` | **1**: `posix/os_sys.cj:102` | `stdlib/libs/std/posix/native/native.c:48` | **C** |
| `posix/native.cj:261` | `chown` | `@FastNative` | **1**: `posix/os_sys.cj:123` | libc `chown` | **C** |
| `posix/native.cj:278` | `CJ_OS_Fchown` | `@FastNative` | **1**: `posix/os_sys.cj:144` | `stdlib/libs/std/posix/native/native.c:102` | **C** |
| `posix/native.cj:295` | `lchown` | `@FastNative` | **1**: `posix/os_sys.cj:166` | libc `lchown` | **C** |
| `posix/native.cj:313` | `fchownat` | `@FastNative` | **1**: `posix/os_sys.cj:192` | libc `fchownat` | **C** |
| `posix/native.cj:328` | `chmod` | `@FastNative` | **1**: `posix/os_sys.cj:215` | libc `chmod` | **C** |
| `posix/native.cj:343` | `CJ_OS_Fchmod` | `@FastNative` | **1**: `posix/os_sys.cj:234` | `stdlib/libs/std/posix/native/native.c:107` | **C** |
| `posix/native.cj:360` | `fchmodat` | `@FastNative` | **1**: `posix/os_sys.cj:256` | libc `fchmodat` | **C** |
| `posix/native.cj:373` | `CJ_OS_Getgid` | `@FastNative` | **1**: `posix/operation_id.cj:262` | `stdlib/libs/std/posix/native/native.c:112` | **C** |
| `posix/native.cj:386` | `CJ_OS_Getuid` | `@FastNative` | **1**: `posix/operation_id.cj:276` | `stdlib/libs/std/posix/native/native.c:117` | **C** |
| `posix/native.cj:400` | `CJ_OS_Setgid` | `@FastNative` | **1**: `posix/operation_id.cj:291` | `stdlib/libs/std/posix/native/native.c:122` | **C** |
| `posix/native.cj:414` | `CJ_OS_Setuid` | `@FastNative` | **1**: `posix/operation_id.cj:306` | `stdlib/libs/std/posix/native/native.c:127` | **C** |
| `posix/native.cj:428` | `CJ_OS_Getpgid` | `@FastNative` | **1**: `posix/operation_id.cj:321` | `stdlib/libs/std/posix/native/native.c:132` | **C** |
| `posix/native.cj:445` | `CJ_OS_Getgroups` | `@FastNative` | **1**: `posix/operation_id.cj:339` | `stdlib/libs/std/posix/native/native.c:137` | **C** |
| `posix/native.cj:458` | `CJ_OS_Getpid` | `@FastNative` | **1**: `posix/operation_id.cj:353` | `stdlib/libs/std/posix/native/native.c:53` | **C** |
| `posix/native.cj:470` | `CJ_OS_Getppid` | `@FastNative` | **1**: `posix/operation_id.cj:367` | `stdlib/libs/std/posix/native/native.c:142` | **C** |
| `posix/native.cj:484` | `CJ_OS_Getpgrp` | `@FastNative` | **1**: `posix/operation_id.cj:382` | `stdlib/libs/std/posix/native/native.c:152` | **C** |
| `posix/native.cj:498` | `CJ_OS_Setpgrp` | `@FastNative` | **1**: `posix/operation_id.cj:397` | `stdlib/libs/std/posix/native/native.c:157` | **C** |
| `posix/native.cj:514` | `CJ_OS_Setpgid` | `@FastNative` | **1**: `posix/operation_id.cj:414` | `stdlib/libs/std/posix/native/native.c:147` | **C** |
| `posix/native.cj:530` | `CJ_OS_Nice` | `@FastNative` | **1**: `posix/operation_id.cj:431` | `stdlib/libs/std/posix/native/native.c:162` | **C** |
| `posix/native.cj:550` | `CJ_OS_Kill` | `@FastNative` | **1**: `posix/operation_id.cj:452` | `stdlib/libs/std/posix/native/native.c:167` | **C** |
| `posix/native.cj:565` | `CJ_OS_Killpg` | `@FastNative` | **1**: `posix/operation_id.cj:468` | `stdlib/libs/std/posix/native/native.c:172` | **C** |
| `posix/native.cj:582` | `gethostname` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:852` | libc `gethostname` | **C** |
| `posix/native.cj:598` | `sethostname` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:879` | libc `sethostname` | **C** |
| `posix/native.cj:612` | `CJ_OS_Getlogin` | `@FastNative` | **1**: `posix/file_dir.cj:895` | `stdlib/libs/std/posix/native/native.c:64` | **C** |
| `posix/native.cj:627` | `chdir` | `@FastNative` | **1**: `posix/file_dir.cj:775` | libc `chdir` | **C** |
| `posix/native.cj:642` | `CJ_OS_Fchdir` | `@FastNative` | **1**: `posix/file_dir.cj:791` | `stdlib/libs/std/posix/native/native.c:177` | **C** |
| `posix/native.cj:645` | `CJ_OS_GetCwd` | `@FastNative` | **1**: `posix/file_dir.cj:804` | `stdlib/libs/std/posix/native/file_dirc.c:92` | **C** |
| `posix/native.cj:661` | `link` | `@FastNative` | **1**: `posix/file_dir.cj:920` | libc `link` | **C** |
| `posix/native.cj:682` | `unlink` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:945` | libc `unlink` | **C** |
| `posix/native.cj:702` | `linkat` | `@FastNative` (`@When[os != "Windows"]`) | **1**: `posix/file_dir.cj:1003` | libc `linkat` | **C** |
| `posix/native.cj:723` | `unlinkat` | `@FastNative` | **1**: `posix/file_dir.cj:1035` | libc `unlinkat` | **C** |
| `posix/native.cj:744` | `symlink` | `@FastNative` | **1**: `posix/file_dir.cj:1063` | libc `symlink` | **C** |
| `posix/native.cj:763` | `symlinkat` | `@FastNative` | **1**: `posix/file_dir.cj:1092` | libc `symlinkat` | **C** |
| `posix/native.cj:778` | `remove` | `@FastNative` | **1**: `posix/file_dir.cj:1111` | libc `remove` | **C** |
| `posix/native.cj:801` | `rename` | `@FastNative` | **1**: `posix/file_dir.cj:1140` | libc `rename` | **C** |
| `posix/native.cj:823` | `renameat` | `@FastNative` | **1**: `posix/file_dir.cj:1171` | libc `renameat` | **C** |
| `posix/native.cj:837` | `CJ_OS_Isatty` | `@FastNative` | **1**: `posix/os_sys.cj:274` | `stdlib/libs/std/posix/native/native.c:58` | **C** |
| `posix/native.cj:839` | `CJ_OS_TtynameR` | `C2NStub` | **1**: `posix/os_sys.cj:290` | `stdlib/libs/std/posix/native/sys.c:22` | **C** |

#### `std.random` (2 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `random/random.cj:15` | `CJ_RANDOM_NanoNow` | `@FastNative` (`@When[arch == "x86_64" \|\| arch == "aarch64" \|\| arch == "arm"]`) | **1**: `random/random.cj:20` | `stdlib/libs/std/random/native/random.c:43` | **C** |
| `random/random.cj:24` | `CJ_RANDOM_GetSeed` | `C2NStub` (`@When[arch != "x86_64" && arch != "aarch64" && arch != "arm"]`) | **1**: `random/random.cj:29` | `stdlib/libs/std/random/native/random.c:34` | **C** |

#### `std.unittest` (40 `foreign func` declarations)

| Decl `file:line` | Symbol | ABI Mode | In-Pkg Calls & Call-Site Anchors | C / C++ Implementation | Bucket |
|---|---|---|---|---|---:|
| `unittest/fuzz.cj:45` | `CJ_MICROFUZZ_FLIP_BIT_FLOAT` | `C2NStub` | **1**: `unittest/fuzz.cj:248` | `stdlib/libs/std/unittest/native/coverage_impl.c:347` | **A** |
| `unittest/fuzz.cj:47` | `CJ_MICROFUZZ_FLIP_BIT_DOUBLE` | `C2NStub` | **1**: `unittest/fuzz.cj:280` | `stdlib/libs/std/unittest/native/coverage_impl.c:356` | **A** |
| `unittest/fuzz.cj:49` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_UINT8` | `C2NStub` | **1**: `unittest/fuzz.cj:107` | `stdlib/libs/std/unittest/native/coverage_impl.c:245` | **B** |
| `unittest/fuzz.cj:51` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_UINT16` | `C2NStub` | **1**: `unittest/fuzz.cj:134` | `stdlib/libs/std/unittest/native/coverage_impl.c:250` | **B** |
| `unittest/fuzz.cj:53` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_UINT32` | `C2NStub` | **1**: `unittest/fuzz.cj:167` | `stdlib/libs/std/unittest/native/coverage_impl.c:255` | **B** |
| `unittest/fuzz.cj:55` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_UINT64` | `C2NStub` | **1**: `unittest/fuzz.cj:198` | `stdlib/libs/std/unittest/native/coverage_impl.c:260` | **B** |
| `unittest/fuzz.cj:57` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FLOAT` | `C2NStub` | **1**: `unittest/fuzz.cj:228` | `stdlib/libs/std/unittest/native/coverage_impl.c:265` | **B** |
| `unittest/fuzz.cj:59` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_DOUBLE` | `C2NStub` | **1**: `unittest/fuzz.cj:260` | `stdlib/libs/std/unittest/native/coverage_impl.c:270` | **B** |
| `unittest/fuzz.cj:61` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_UINT8` | `C2NStub` | **1**: `unittest/fuzz.cj:113` | `stdlib/libs/std/unittest/native/coverage_impl.c:275` | **B** |
| `unittest/fuzz.cj:63` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_UINT16` | `C2NStub` | **1**: `unittest/fuzz.cj:140` | `stdlib/libs/std/unittest/native/coverage_impl.c:280` | **B** |
| `unittest/fuzz.cj:65` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_UINT32` | `C2NStub` | **1**: `unittest/fuzz.cj:173` | `stdlib/libs/std/unittest/native/coverage_impl.c:285` | **B** |
| `unittest/fuzz.cj:67` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_UINT64` | `C2NStub` | **1**: `unittest/fuzz.cj:204` | `stdlib/libs/std/unittest/native/coverage_impl.c:290` | **B** |
| `unittest/fuzz.cj:69` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_FLOAT` | `C2NStub` | **1**: `unittest/fuzz.cj:234` | `stdlib/libs/std/unittest/native/coverage_impl.c:295` | **B** |
| `unittest/fuzz.cj:71` | `CJ_MICROFUZZ_RANDOM_RECENT_CMP_VALUE_FOR_KEY_DOUBLE` | `C2NStub` | **1**: `unittest/fuzz.cj:266` | `stdlib/libs/std/unittest/native/coverage_impl.c:300` | **B** |
| `unittest/fuzz.cj:73` | `CJ_MICROFUZZ_ENABLE_TRACE` | `C2NStub` | **1**: `unittest/test_case_executor.cj:167` | `stdlib/libs/std/unittest/native/coverage_impl.c:125` | **B** |
| `unittest/fuzz.cj:75` | `CJ_MICROFUZZ_DISABLE_TRACE` | `C2NStub` | **1**: `unittest/test_case_executor.cj:169` | `stdlib/libs/std/unittest/native/coverage_impl.c:130` | **B** |
| `unittest/fuzz.cj:77` | `CJ_MICROFUZZ_RESET_LOCAL_COVERAGE_INFO` | `C2NStub` | **1**: `unittest/test_case_executor.cj:166` | `stdlib/libs/std/unittest/native/coverage_impl.c:311` | **B** |
| `unittest/fuzz.cj:79` | `CJ_MICROFUZZ_RESET_ALL_COVERAGE_INFO` | `C2NStub` | **1**: `unittest/test_case_executor.cj:151` | `stdlib/libs/std/unittest/native/coverage_impl.c:320` | **B** |
| `unittest/fuzz.cj:81` | `CJ_MICROFUZZ_HAS_NEW_COVERAGE` | `C2NStub` | **1**: `unittest/fuzz.cj:550` | `stdlib/libs/std/unittest/native/coverage_impl.c:145` | **B** |
| `unittest/fuzz.cj:83` | `CJ_MICROFUZZ_IS_INITIALIZED` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/unittest/native/coverage_impl.c:140` | **B** |
| `unittest/fuzz.cj:85` | `CJ_MICROFUZZ_GLOBAL_EDGE_COVERAGE_EST` | `C2NStub` | **1**: `unittest/fuzz.cj:90` | `stdlib/libs/std/unittest/native/coverage_impl.c:337` | **B** |
| `unittest/fuzz.cj:87` | `CJ_MICROFUZZ_SET_DBG_CALLBACK` | `C2NStub` | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/unittest/native/coverage_impl.c:155` | **B** |
| `unittest/measurements.cj:255` | `GetRdtsc` | `C2NStub` (`@When[arch=="x86_64"]`) | **0** *(uncalled in `.cj`)* | `stdlib/libs/std/unittest/native/cpu_counters.c:114` | **A** |
| `unittest/measurements.cj:257` | `GetRdtscp` | `C2NStub` (`@When[arch=="x86_64"]`) | **1**: `unittest/measurements.cj:265` | `stdlib/libs/std/unittest/native/cpu_counters.c:108` | **A** |
| `unittest/measurements.cj:286` | `InitPerf` | `C2NStub` (`@When[os=="Linux"]`) | **1**: `unittest/measurements.cj:301` | `stdlib/libs/std/unittest/native/cpu_counters.c:51` | **C** |
| `unittest/measurements.cj:289` | `ReadPerf` | `C2NStub` (`@When[os=="Linux"]`) | **1**: `unittest/measurements.cj:319` | `stdlib/libs/std/unittest/native/cpu_counters.c:85` | **C** |
| `unittest/pretty_console.cj:13` | `EnableANSITerminal` | `C2NStub` | **1**: `unittest/pretty_console.cj:36` | `stdlib/libs/std/unittest/native/terminal_ansi.c:55` | **C** |
| `unittest/pretty_console.cj:15` | `DisableANSITerminal` | `C2NStub` | **1**: `unittest/pretty_console.cj:38` | `stdlib/libs/std/unittest/native/terminal_ansi.c:77` | **C** |
| `unittest/pretty_console.cj:261` | `SetConsoleOutputCP` | `C2NStub` (`@When[os == "Windows"]`) | **1**: `unittest/pretty_console.cj:266` | Win32 `kernel32!SetConsoleOutputCP` | **C** |
| `unittest/pretty_console.cj:269` | `GetTerminalWidth` | `C2NStub` | **1**: `unittest/pretty_console.cj:115` | `stdlib/libs/std/unittest/native/terminal_size.c:20` | **C** |
| `unittest/pretty_console.cj:271` | `GetTerminalHeight` | `C2NStub` | **1**: `unittest/pretty_console.cj:103` | `stdlib/libs/std/unittest/native/terminal_size.c:30` | **C** |
| `unittest/util.cj:18` | `CJ_FS_IsFileORLinkToFile` | `C2NStub` (`@When[!wasm32_js]`) | **1**: `unittest/util.cj:142` | `stdlib/libs/std/fs/native/file_system_unix.c:258` | **C** |
| `unittest/util.cj:20` | `CJ_FS_IsDirORLinkToFDir` | `C2NStub` (`@When[!wasm32_js]`) | **1**: `unittest/util.cj:157` | `stdlib/libs/std/fs/native/file_system_unix.c:268` | **C** |
| `unittest/common/json_write_buffer.cj:11` | `memcpy` | `@FastNative` | **1**: `unittest/common/json_write_buffer.cj:21` | libc `memcpy` | **A** |
| `unittest/common/json_write_buffer.cj:27` | `strlen` | `@FastNative` | **1**: `unittest/common/json_write_buffer.cj:130` | libc `strlen` | **A** |
| `unittest/common/json_write_buffer.cj:30` | `CJ_CORE_Float64ToCPointer` | `@FastNative` | **1**: `unittest/common/json_write_buffer.cj:126` | `stdlib/libs/std/core/native/string.c:37` | **A** |
| `unittest/tests/ansi_snapshot_linux.cj:12` | `getrlimit` | `C2NStub` | **1**: `unittest/tests/ansi_snapshot_linux.cj:19` | libc `getrlimit` | **C** |
| `unittest/tests/ansi_snapshot_linux.cj:13` | `setrlimit` | `C2NStub` | **2**: `unittest/tests/ansi_snapshot_linux.cj:21`, `unittest/tests/ansi_snapshot_linux.cj:23` | libc `setrlimit` | **C** |
| `unittest/tests/guided_seed_order.cj:8` | `__cj_sancov_pc_guard_ctor` | `C2NStub` | **1**: `unittest/tests/guided_seed_order.cj:27` | `stdlib/libs/std/unittest/native/coverage_impl.c:559` | **B** |
| `unittest/tests/guided_seed_order.cj:9` | `__sanitizer_cov_trace_pc_guard` | `C2NStub` | **1**: `unittest/tests/guided_seed_order.cj:34` | `stdlib/libs/std/unittest/native/coverage_impl.c:539` | **B** |

### 1.4 Complete Inventory of All 151 Hidden Bucket-B `@Intrinsic` Runtime Calls

*(The remaining **166** of **317** `@Intrinsic` declarations — `std.core` [102: `core/comparable.cj:12-207` (66), `core/array_intrinsic.cj:43-109` element access/size/init (15), `core/atomic.cj:16-25` (4), `core/c_pointer_resource.cj:12-21` + `core/c_string_resource.cj:21` (5), `core/float.cj:14` `bitCast` (1), `core/libc.cj:12-15` `sizeOfType`/`alignOfType` (2), `core/object.cj:48-68` `zeroValue*`/`intrinsicRefEq*` (6), `core/string.cj:13,17,26` `vectorCompare32`/`vectorIndexByte32` (3)], `std.math` [`math/native_cjnative.cj:17-62` (16)], `std.overflow` [`overflow/*.cj` (36)], `std.sync` [`sync/atomic.cj:33-63` (9)], `std.runtime` [`blackBox`/`intrinsicRefEqFunc` (2)], and `std.regex` [`regex/regex.cj:18` `blackBox` (1)] — already lower directly to pure LLVM IR with zero C/C++ runtime call.)*

| Package & Decl `file:line` | `@Intrinsic` Function(s) | Count | Lowered `CJ_MCC_*` / `CJ_MRT_*` Symbol (`IRBuilderIntrinsic.cj` / `CJRuntimeLowering.cpp`) | Target `cjcj-runtime` Module |
|---|---|---:|---|---|
| `core/array_intrinsic.cj:15-26` | `acquireRawData` (2), `releaseRawData` (2) | 4 | `CJ_MCC_AcquireRawData` (`CompilerCalls.cpp:1223`, safepoint-capable), `CJ_MCC_ReleaseRawData` (`:1251`) | **Retire** in Bucket A via `RawArray` `addrspace(1)`; residual FFI pinning -> `rt_zgc` |
| `core/array_intrinsic.cj:29-39,87-98` | `intrinsicBuiltInCopyTo` (3), `arrayClone` (1), `rawArrayAllocate{,2,3}` (3) | 7 | `CJ_MCC_NewArray{8,16,32,64,Generic}` / `CJ_MCC_NewObjArray` (`CompilerCalls.cpp:170-260,2993`), `CJ_MCC_NewLocalArray*`, `llvm.cj.array.copy.*` | **L2 `rt_zgc`** TLAB bump-pointer inline fast path + **L1 `rt_obj`** `MArray` |
| `core/exception.cj:12-15`, `core/string_dedup.cj:12` | `fillInStackTrace`, `decodeStackTrace`, `canonicalizeStringBacking` | 3 | `CJ_MCC_FillInStackTrace` (`CompilerCalls.cpp:843`), `CJ_MCC_DecodeStackTrace` (`:947`), `CJ_MCC_StringDedupCanonical` (`:942`) | **L1 `rt_obj`** `stackmap.cj` unwinder + **L2 `rt_zgc`** string dedup |
| `core/exclusive_scope.cj:40`, `core/extern_runtime.cj:14-19` | `exclusiveScopeImpl`, `getExtern`, `setExtern` | 3 | `ExclusiveScope.S` stub; `CJ_MCC_GetExportedRef` / `CJ_MCC_CreateExportHandle` (`CJRuntimeLowering.cpp:159-161`) | **L3 `rt_sched`** thread pin + **L4 `rt_api`** handle table |
| `core/future.cj:12-21` | `futureInit`, `futureIsComplete`, `futureWait`, `futureNotifyAll` | 4 | `CJ_MCC_Future{Init,IsComplete,Wait,NotifyAll}` (`IRBuilderIntrinsic.cj:18-21`) | **L3 `rt_sched`** pure-Cangjie `Future` + `WaitQueue` |
| `core/reference.cj:241-247` | `referenceInvokeFinalize`, `referenceWaitPending`, `referenceRuntimeRunning`, `referenceNanoTime` | 4 | Reference processor hooks (`IntrinsicsDispatcher.cj:171-174`; `MCC_NewWeakRefObject` at `CompilerCalls.cpp:138`) | **L2 `rt_zgc`** `ZReferenceProcessor` + **L0 `rt_sys`** `clock_gettime` |
| `core/reference_sync.cj:35-51` | `mutex{Init,Lock,TryLock,CheckStatus,Unlock}` (5), `monitor{Init,Wait,Notify,NotifyAll}` (4) | 9 | `CJ_MCC_Mutex*`, `CJ_MCC_WaitQueueForMonitorInit`, `CJ_MCC_Monitor*` (`IRBuilderIntrinsic.cj:25-34`, `runtime/src/Sync/Sync.cpp`) | **L3 `rt_sched`** pure-Cangjie `FutexMutex` + CJThread-parking `WaitQueue` |
| `core/sleep.cj:20` | `intrinsicSleep` | 1 | `CJ_MRT_Sleep` (`IRBuilderIntrinsic.cj:38`, `CjWasmRuntime.c:887`) | **L3 `rt_sched`** timer-wheel CJThread park |
| `core/thread.cj:13-25`, `core/thread_common.cj:12` | `isThreadObjectInited`, `getThreadObject`, `setThreadObject`, `dump{All,Current}Thread*Info` | 5 | `CJ_MCC_{IsThreadObjectInited,GetCurrentCJThreadObject,SetCurrentCJThreadObject}` (`:22-24`), `CJ_MCC_Get{All,Current}ThreadSnapshot` (`:380,391`) | **L3 `rt_sched`** `ThreadLocalData.cjthread@16` direct load/store + Handshake walk |
| `interop/interop.cj:12-21` | `GetExportedRef`, `RemoveExportedRef`, `CrossAccessBarrier`, `CreateExportHandle` | 4 | `CJ_MCC_{GetExportedRef,RemoveExportedRef,CrossAccessBarrier,CreateExportHandle}` (`CJRuntimeLowering.cpp:158-161`) | **L4 `rt_api`** + **L2 `rt_zgc`** cross-VM handle table |
| `reflect/intrinsic_cjnative.cj:15-284` | All 87 reflection intrinsics (`isInterface`..`getEnumConstructorInfoFromAny`) | 87 | `CJ_MCC_IsInterface`..`CJ_MCC_GetEnumConstructorInfoFromAny` (`IRBuilderIntrinsic.cj:40-126`, `CompilerCalls.cpp:1800-2900`, `TypeInfoManager.cpp`) | **L1 `rt_obj`** `TypeInfo` (96 B native / 56 B Wasm32) direct field readers & dynamic method invoker |
| `runtime/runtime_{gc,memoryInfo,processorInfo,threadInfo}.cj` | `invokeGC`, `getCjGC{Count,Time,FreedSize}`, `setCjGCThreshold`, `get{Max,Allocated,Real}*HeapSize`, `dumpCjHeapData`, `{start,stop}CjCPUProfiling`, `get{,Blocking,Native}ThreadNumber` | 14 | `llvm.cj.*` -> `CJ_MCC_InvokeGC`..`CJ_MCC_StopCpuProfiling` (`CJRuntimeLowering.cpp:95,131-150`) | **L2 `rt_zgc`** atomic stats/triggers + **L3 `rt_sched`** thread counters + **L4 `rt_api`** profiler |
| `sync/native.cj:13-23` | `multiConditionMonitor{Wait,Notify,NotifyAll}` (3), `waitQueueInit` (1) | 4 | `CJ_MCC_MultiConditionMonitor*`, `CJ_MCC_WaitQueueInit` (`IRBuilderIntrinsic.cj:30,35-37`) | **L3 `rt_sched`** pure-Cangjie `WaitQueue` |
| `unittest/mock/internal/instrinsics.cj:12-16` | `createMock`, `createSpy` | 2 | Compiler mock/spy vtable synthesis | Compiler CHIR/CodeGen mock pass |
| **TOTAL** | **151 Bucket-B Runtime-Call `@Intrinsic` Declarations** | **151** | — | — |

---

## 2 · Four-Bucket Classification & Elimination Architecture

### 2.1 Bucket A — Immediate Zero-FFI Pure Cangjie + LLVM Intrinsics (**101 decls / 81 unique symbols / 188 direct calls**)

Every boundary in Bucket A performs **pure computation or userspace buffer manipulation** with zero kernel or GC-internal dependency. Crossing C-FFI here is a pure net loss: it forces `acquireArrayRawData`/`releaseArrayRawData` pinning (`CJ_MCC_AcquireRawData` + `CJ_MCC_ReleaseRawData`), blocks `@Frozen` CHIR/LLVM inlining and auto-vectorization, and frequently allocates temporary `malloc`/`free` C buffers just to return bytes to Cangjie.

| Bucket A Sub-Group | Decls (Calls) | Exact `std.*` Anchors | Current C Glue Deleted / Bypassed | Pure-Cangjie + LLVM Intrinsic Replacement | Per-Call Overhead Eliminated |
|---|---:|---|---|---|---|
| **A1. Float BitCast Hashing** | 2 (9) | `core/native.cj:12,15` (`CJ_CORE_Float{64,32}ToHash`), called at `core/hashable.cj:402,411,420,548,557,566,695,704,713` | `core/native/math.c:102-110` (has C strict-aliasing UB `*(int64_t*)&x`) | `Int64(this.toBits())` via existing `@Intrinsic bitCast` (`core/float.cj:14` -> 1-cycle `vmovq`) | **~10–18 cycles/hash** + enables loop vectorization & constant folding |
| **A2. Endian & Byte-Swap** | 4 (4) | `binary/binary.cj:451,454,457` (`CJ_Bswap{64,32,16}`), `core/endian.cj:37` (`CJ_PlatformEndian`) | **Deletes `core/native/endian.c` (113 LOC)** & fixes **2 upstream C bugs** (`endian.c:77,88-112`) | `@Frozen` pure-Cangjie shift-mask byte swap (LLVM recognizes & lowers to **1 `bswap`/`rev` instruction**) + compile-time constant `Endian.Little` | **~10–16 cycles/swap**; makes **`std.binary` 100% Zero-FFI** |
| **A3. String / UTF-8 / Substring / Memcmp** | 12 (15) | `core/native.cj:18,68,71,80,84,88,91,95`, `core/string.cj:20,23`, `io/byte_buffer.cj:12,15` | **Deletes `core/native/{wyhash.c,SIMD_support.c,string_strstr.c,string_SIMD*.c}`** | `compareBytes` (`vectorCompare32`) in `startsWith`/`endsWith`; 64-bit SWAR UTF-8 rune counter; `vectorIndexByte32` loop + `VArray<Int64,$32>` two-way substring search | **~75–120 cycles/call** (5 C/C++ calls incl. 2 `AcquireRawData` pins); **~350+ cycles + `malloc`/`free`** on `split`/`replace` |
| **A4. Int / UInt / Float Formatting & Parsing** | 18 (31) | `core/native.cj:74,77`, `io/string_writer.cj:34,37,40,43`, `console/console.cj:18,21,24`, `env/native.cj:16,19,22`, `convert/formattable.cj:18,21`, `convert/parsable.cj:19,22`, `ast/ffi.cj:53`, `unittest/common/json_write_buffer.cj:30` | **Deletes `convert/native/{string.c,floatparse.c}`** & `core/native/string.c:19-108` | Reuse `std.core`'s 2-digit table (`writeDigits64`, `writeFloat64Fixed6` at `core/string_builder.cj:662-872`) + Ryu/Dragonbox float formatter & Clinger/Lemire fallback | **~90–140 cycles/int** (3 FFI calls); **~350–600 cycles + `malloc`/`free` per float** (6 FFI calls); makes **`std.convert` & `std.io` 100% Zero-FFI** |
| **A5. Console `print` Primitive Formatters** | 5 (27) | `core/native.cj:29,32,35,38,41` (`CJ_CORE_Print{Bool,Char,Float,Signed,Unsigned}`) | **Deletes `core/native/string_utf8.c`** & `printf` formatting in `core/native/print.c:120-185` | Format into 64 B stack `VArray<UInt8, $64>` via `writeDigits64` / `Rune.intoUtf8Array` -> 1 `CJ_CORE_PrintUTF8` write | **~120–300 cycles/print** (eliminates glibc `vfprintf` format parser & locale lock) |
| **A6. `ArrayBlockingQueue` Atomic Slot Array** | 4 (12) | `collection/concurrent/array_blocking_queue.cj:20,23,26,29` (`CjStdSyncState{Init,Load,Store,Cas}`) | **Deletes `collection/concurrent/native/array_blocking_queue_ffi.c` (54 LOC)** | Bit-packed `Array<AtomicUInt64>((capacity + 7) >> 3, ...)` (8 byte-states per `AtomicUInt64`), removing `~init()` `LibC.free`! | **~12–25 cycles/op** + eliminates `~init` finalizer registration & off-heap `malloc`/`free`; makes **`std.collection` 100% Zero-FFI** |
| **A7. `std.math` `pow(Float64,Int64)` & `libm` Wrappers** | 31 (46) | `math/native.cj:12,20-107` (`CJ_CORE_FastPowerDoubleInt64` + 30 `CJ_MATH_*`) | **Deletes `core/native/math.c` & `math/native/math.c` (159 LOC)** | Iterative `@Frozen` squaring / `@llvm.powi.f64.i64` for `pow(Float64,Int64)`; LLVM `frem` for `fmod`; LLVM `llvm.{tan,asin,acos,atan,atan2,sinh,cosh,tanh}` + pure-Cangjie IEEE-754 `asinh/acosh/atanh/cbrt/erf/tgamma` (musl/openlibm port) | **~30–180 cycles** on `pow(Float64,Int64)` (removes up to 64 recursive C frames); makes **`std.math` 100% Zero-FFI** |
| **A8. `memcpy`/`strlen`/`strcmp` & `atexit` Spinlock** | 16 (35) | `memcpy` (7 decls: `core`, `io`, `console`, `env`, `fs`, `process`, `unittest`), `strlen` (4 decls), `strcmp`/`strncmp`/`strcasecmp` (3 decls), `CJ_CORE_AtExitCallbackList{Lock,Unlook}` (2 decls) | **Deletes `core/native/atexit.c` spinlock**; removes cross-pkg `memcpy`/`strlen` FFI | `intrinsicBuiltInCopyTo` (`llvm.memmove`) for managed arrays; pure-Cangjie 8-byte SWAR `cstrLen`/`cstrEq` on `CPointer<UInt8>`; `AtomicBool` TAS spinlock in `core/atexit.cj` | **~8–45 cycles/call** + full LLVM `memcpy` lowering |
| **A9. Userspace `SocketBuffer` State & Microfuzz/RDTSC** | 9 (9) | `net/socket_buffer.cj:22,36,38,40,42` (`CJ_SOCKET_Buffer{Init,RCopy,WCopy,Close,SetHandle}`), `unittest/fuzz.cj:45,47`, `unittest/measurements.cj:255,257` | Retires `net/native/socket_buffer.c` off-heap refcounted C struct; retires `cpu_counters.c` RDTSC | Managed Cangjie buffer + `AtomicInt64` fd/refcount in `std.net` (**eliminates 5 `C2NStub` calls = ~350 cycles/op!**); `Float{32,64}.fromBits(x.toBits() ^ (1 << bit))`; `llvm.readcyclecounter` | **~70–95 cycles/call** (`C2NStub` -> 1-instruction XOR / `rdtsc`) |

---

### 2.2 Bucket B — C++ Runtime Wrapper -> Direct Pure-Cangjie `cjcj-runtime` Call (**72 `foreign` decls + 151 `@Intrinsic` decls**)

Bucket B functions cross into `cangjie-runtime` (`CompilerCalls.cpp`, `CangjieRuntimeApi.cpp`, `CjScheduler.cpp`, `TypeInfoManager.cpp`, `Sync/Sync.cpp`, `CJThread/src/aio/sock/`) or compiler sanitizer runtime (`coverage_impl.c`). Under `DESIGN.md` (§2–§4) and `COMPILER_PREREQS.md` (PR-1..PR-11), these C++ wrappers are replaced by pure-Cangjie `@RuntimeFn` functions in `cjcj-runtime`, eliminating **both** `CJ_MCC_C2NStub` (240 B frame) **and** `CalleeSavedStub.S` (72 C2R stubs, 64 B frame + `MRT_GetThreadLocalData@PLT`):

1. **L1 `rt_obj` (`TypeInfo`, Reflection, `MArray`, StackTrace — 87 `std.reflect` + 4 `std.core` `@Intrinsic`s)**:
   - Under the verified ground-truth ABI (`DESIGN.md` §2, `#371`/`#384`: `BaseObject` = **8 B** `StateWord` with low 48b `TypeInfo*`; 64-bit `TypeInfo` = **96 B** at `CangjieRuntimeLayout.h:19-59`; Wasm32 `CjwTI` = **56 B** at `CjWasmRuntime.c:249`), **24+ `std.reflect` `CJ_MCC_*` calls** (`MCC_IsClass` at `CompilerCalls.cpp:1804`, `MCC_IsInterface`, `MCC_IsStruct`, `MCC_IsPrimitive`, `MCC_IsTuple`, `MCC_IsEnum`, `MCC_GetObjClass` at `:475`, `MCC_GetSuperTypeInfo` at `:2093`, `MCC_GetTypeName`, `MCC_GetTypeArgs`, `MCC_GetTypeInfoModifier`) are literally **1–3 memory loads** (`ti->type@+8`, `ti->flag@+9`, `ti->name@+0`, `ti->typeArgs@+48`, `ti->superTypeInfo@+64`) currently paying ~30 cycles of C2R stub + C++ call overhead! As loop-free `@Frozen @RuntimeFn(safepoint: false)` leaves (`COMPILER_PREREQS.md` PR-1 & PR-9, `#386`), they inline safely into `gc "cangjie"` callers to **single load/cmp instructions**.
   - `fillInStackTrace` (`CompilerCalls.cpp:843`) and `decodeStackTrace` (`:947`) bind directly to `rt_obj/stackmap.cj` (`FindRow` binary search over `cjmeta_funcmap3`, zero heap allocation).
2. **L2 `rt_zgc` & Stage-A `rt_wasm` (Allocation, Pinning, `WeakRef`, GC Stats — 1 `foreign` + 25 `@Intrinsic`s)**:
   - `rawArrayAllocate*`, `arrayClone`, `intrinsicBuiltInCopyTo`, `WeakRef` (`MCC_NewWeakRefObject` at `CompilerCalls.cpp:138`), `canonicalizeStringBacking` (`:942`), `CJ_MCC_GetAllocatedLocalObjectSize` (`:3225`), and the 9 `std.runtime` GC/heap intrinsics (`invokeGC`, `getCjGC*`, `get*HeapSize`, `dumpCjHeapData`) bind directly to `rt_zgc` (`ThreadLocalData.buffer@0` TLAB bump-pointer fast path and `ZPageAllocator`/`ZStat` atomics) and `rt_wasm` (`cjw_heap_alloc` / mark-sweep stats).
3. **L3 `rt_sched` (`CJThread`, `Mutex`/`Monitor`, `Future`, `ObjectPool` TLS ID, M:N Async Socket Poller — 46 `foreign` + 23 `@Intrinsic`s)**:
   - **Critical Fix in `std.objectpool` (`objectpool/objectpool.cj:14,34,48`)**: `CJ_Gettid()` currently executes `syscall(SYS_gettid)` (**~150–300 cycles kernel entry!**) on *every* `ObjectPool.get()` and `put()`! Replacing it with a 1-instruction `@RuntimeFn` read of `ThreadLocalData.tid@56` (or `cjthread@16 -> id`) via `%r15`/`x28` cuts cost from ~200 cycles to **1 cycle**.
   - `Mutex`/`Monitor`/`WaitQueue`/`MultiConditionMonitor` (13 intrinsics), `Future` (4 intrinsics), `intrinsicSleep` (`CJ_MRT_Sleep`), `spawn` (`CJ_MCC_NewCJThread`), `CJ_MRT_{GetCurrentCJThread,GetCJThreadId,GetCJThreadState,SetCJThreadName}` (`core/thread.cj:28-37`), and `CJ_Schedule{Start,Stop,Dump}Trace` (`runtime/runtime_trace.cj:39-43`) call directly into `rt_sched` (`cjthread.cj`, `work_deque.cj`, `handshake.cj`, futex wait-queues).
   - `std.net`'s **33 M:N socket FFI functions** (`28 CJ_MRT_Sock*` in `net/socket_ffi_cjnative.cj:16-141` + `5 CJ_Sock*` in `net/dns.cj:63` & `net/socket_ffi.cj:264-270`, mapped via `schedule_rename.h:50-143` to `runtime/src/CJThread/src/aio/sock/`) split cleanly into **pure-Cangjie `rt_sched` readiness parking** (`epoll`/`kqueue`/`IOCP` wait-queue) + **thin `rt_sys` non-blocking `socket`/`connect`/`accept4`/`recv`/`send` syscalls**, retiring ~9,000 LOC of C `CJThread/src/aio/` glue!
4. **L4 `rt_api` & SanCov Instrumentation (`FiniCJRuntime`, `GetCommandLineArgs`, Signals, Profiler, Microfuzz — 25 `foreign` + 6 `@Intrinsic`s)**:
   - `CJ_MRT_GetCommandLineArgs` (3 decls), `FiniCJRuntime` (2 decls), `CJ_MCC_{Add,Remove}SignalHandler` (2 decls), `{start,stop}CjCPUProfiling` (2 intrinsics), `std.interop` export handles (4 intrinsics), and `std.unittest`'s 22 SanitizerCoverage trace-pc-guard state functions (`unittest/fuzz.cj:49-87`, `unittest/tests/guided_seed_order.cj:8-9` -> exported directly from Cangjie once `COMPILER_PREREQS.md` PR-1 bare `@Export` lands).

---

### 2.3 Bucket C — Direct OS Syscall / Thin `libc` Only, Zero C++ Glue (**223 decls / 191 unique symbols / 258 direct calls + 299 `LibC.*` calls**)

Bucket C comprises genuine OS kernel boundaries across `std.posix` (57), `std.fs` (46), `std.process` (39), `std.env` (28), `std.net` (15), `std.unittest` (11), `std.time` (9), `std.core` (8), `std.console` (5), `std.runtime` (3), and `std.random` (2). Audit of the 59 `.c` files under `stdlib/libs/std/**/native/` reveals **three systematic structural taxes** to strip in `cjcj-runtime` (`rt_sys`):

1. **Eliminate Heap-Allocating C Marshaling Middlemen (`77 LibC.free` calls in `std.fs`, `36` in `std.posix`, `31` in `std.process`, `28` in `std.net`, `18` in `std.time`, `14` in `std.env`)**:
   - Upstream C wrappers (`fs/native/file_system_unix.c`, `process/native/process_ffi_unix.c`, `time/native/timezone.c`, `net/native/utils.c`) repeatedly `malloc` small return structs/strings in C, copy via `securec` `memcpy_s`, return a raw pointer across `C2NStub`, copy *again* into a Cangjie `String`/`Array<Byte>`, and call `LibC.free`!
   - *Note*: `CJ_FS_NormalizePathInto` (`fs/native.cj:20`) and `CJ_FS_OpenFileInto` (`fs/native.cj:52`) already proved the fix (leaving **18 old `CJ_FS_*` `foreign func`s at 0 calls — dead declarations** ready to delete!). Passing caller-owned stack `VArray<UInt8, $N>` / out-structs directly to thin `rt_sys` syscalls (`openat`, `fstatat`, `read`, `write`, `getdents64`, `readlinkat`, `clock_gettime`, `getentropy`) eliminates every intermediate `malloc`/`free` and retires `file_system_unix.c` (1,390 LOC) and `process_ffi_unix.c` (960 LOC).
2. **Add Missing `@FastNative` on Guaranteed Non-Blocking OS Queries**:
   - Non-blocking leaf calls currently missing `@FastNative` (thus paying the full 240 B `CJ_MCC_C2NStub` tax unnecessarily!) include: `CJ_RANDOM_GetSeed` (`random/random.cj:24`), `GetTerminalWidth`/`GetTerminalHeight` (`unittest/pretty_console.cj:269-271` -> `ioctl(TIOCGWINSZ)`), `getrlimit`/`setrlimit` (`unittest/tests/ansi_snapshot_linux.cj:12-13`), `CJ_RawAddressCreate`/`LenGet`/`Destroy` & `CJ_{Get,Set}OptionInt` (`net/socket_ffi.cj:280-288`), and `CJ_OS_GetCurrentPid`/`CJ_OS_FreeProcess*` (`process/native.cj:30-38`, which ARE marked `@FastNative` in `env/native.cj:49-55` but forgot `@FastNative` in `process/native.cj`!). *(Blocking syscalls like `read`, `write`, `WaitSubProcessExit`, `getaddrinfo` MUST keep saferegion transitions so ZGC handshakes never stall on blocked OS threads.)*
3. **Retire `libboundscheck` (`securec`) from All Thin OS Shims**:
   - `std.core` (`core/native.cj:51`) and `std.io` (`io/string_writer.cj:20`) already replaced `foreign func memcpy_s` with 6-line pure-Cangjie bounds checks over `memcpy`. Applying the same invariant in Cangjie callers removes `securec.h` from every Bucket C shim.

---

### 2.4 Bucket D — External C / C++ Libraries (**33 decls / 33 unique symbols / 41 direct calls + Build-System Audit**)

| External Library | Where Linked Today | `std.*` `foreign` Decls (Calls) | Exact Source Anchors | Pure-Cangjie / Zero-C++ Replacement Strategy |
|---|---|---:|---|---|
| **`libpcre2-8`** | `stdlib/third_party/cmake/Pcre2.cmake` -> `std.regex` | **17** (17) | `regex/native.cj:37-72` (13 decls), `regex/regex.cj:21-29` (4 decls) -> `regex/native/regex_match.c:1-935` | **Pure-Cangjie linear-time `O(n)` automaton engine** (RE2/Rust-`regex` architecture: AST parser -> UTF-8 byte compiler -> PikeVM + lazy DFA + SIMD literal prefilter via `vectorIndexByte32`). Eliminates PCRE2 catastrophic backtracking DoS, 11 `acquireArrayRawData` pins, and the entire third-party C build; optional thin PCRE2 fallback in `stdx` only if PCRE backreferences (`\1`) are requested. |
| **`libcangjie-ast-support` + `flatbuffers`** | `STD_AST_DEPENDENCIES` (`LibraryDependencies.cmake:78-84`) -> `std.ast` | **16** (24) *(+1 Bucket A float fmt)* | `ast/ffi.cj:19-50` -> `ast/native/ast_api.cpp:302-680` (marshals FlatBuffers AST buffers across C++ compiler frontend, causing **48 `LibC.*` calls**!) | **Direct pure-Cangjie self-hosted frontend binding**: `cjcj` (`wt_007_int/packages/{parse,ast}/`) ALREADY implements the full Cangjie lexer & parser in pure Cangjie! Exposing `cjcj`'s pure-Cangjie lexer/parser directly to `std.ast` eliminates `ast_api.cpp`, `flatbuffers` serialization/deserialization, C++ `libstdc++`, and all 48 `malloc`/`free` calls. |
| **`libboundscheck` (`securec`)** | `stdlib/third_party/boundscheck` & `runtime/src/Base/securec/` | **0** direct `.cj` decls *(used inside C glue)* | `stdlib/third_party/CMakeLists.txt`, `runtime/config.cmake` (`memcpy_s`, `memset_s`, `memmove_s`, `snprintf_s`) | **100% Retireable**: `std.*` `.cj` code already uses pure-Cangjie bounds checks + `intrinsicBuiltInCopyTo`/`memcpy` (`core/native.cj:51`). Once Bucket A/B C/C++ glue is retired and Bucket C becomes thin `rt_sys` syscalls, `libcangjie-boundscheck.so` is deleted completely (removing the 2-SO `sodepot` deployment hazard noted in `AGENTS.md` §六!). |
| **`zlib`** *(CMake-only in `stdlib`; active in `cangjie-stdx`)* | `stdlib/CMakeLists.txt:226-228` (`CANGJIE_ZLIB_SOURCE_DIR`) — **0 consumers in `std.*`** | **0 in `std.*`** *(active in `stdx.compress.zlib`)* | `stdlib/CMakeLists.txt:226-228`, `stdlib/libs/cmake/LibraryDependencies.cmake` | **Immediate**: Delete dead `CANGJIE_ZLIB_SOURCE_DIR` from `stdlib/CMakeLists.txt`. **For `stdx.compress.zlib`**: pure-Cangjie DEFLATE/Inflate + hardware-intrinsic PCLMULQDQ/PMULL CRC32 & SIMD Adler32 (`miniz`/`fdeflate`-style ~1.8K LOC pure Cangjie, 100% Wasm32/native portable). |
| **`openssl` (`libcrypto`/`libssl`)** *(CMake-only in `stdlib`; active in `cangjie-stdx`)* | `stdlib/CMakeLists.txt:210-216` (`PrepareOpenSSL.cmake`) — **0 consumers in `std.*`** (`std.crypto` is 0-FFI!) | **0 in `std.*`** *(active in `stdx.crypto` & `stdx.net.tls`)* | `stdlib/CMakeLists.txt:210-216`, `stdlib/cmake/modules/PrepareOpenSSL.cmake`, `crypto/{digest/cryptolib.cj,cipher/cipher.cj}` | **Immediate**: Delete dead `PrepareOpenSSL` from `stdlib/CMakeLists.txt` (`std.crypto` has 0 C code; `std.random` uses `clock_gettime`/`getentropy`, not `RAND_bytes`). **For `stdx`**: pure-Cangjie SHA-256/SHA-512/HMAC/HKDF/ChaCha20-Poly1305/AES-GCM (via AES-NI/ARMv8-CE intrinsics) for portable zero-C Wasm32+native digest/AEAD, keeping thin `@FastNative` system TLS / AWS-LC / BoringSSL C-ABI option only where FIPS X.509 PKI is required. |

---

## 3 · Top 10 Highest-ROI Immediate Bucket A Eliminations for `@opt-stdlib-zero-ffi`

Every item below requires **ZERO compiler changes**, preserves **100% public API & exception semantics**, works identically across **`x86_64`, `aarch64`, `wasm32-wasi`, `wasm32-wasip2`, `wasm32-js`, and `--local-mode-api` (`@local!` / `@local?`)**, and keeps all loops on managed `RawArray<Byte>` (`addrspace(1)`) so ZGC loop-backedge safepoints (`PlaceSafepoints.cpp:1660-1675`, `#385`) relocate buffers automatically with **zero `acquireRawData` pinning**.

| Rank | Target Boundary & Exact `file:line` | FFI / Pinning / Heap Tax Eliminated per Call | Clean Pure-Cangjie Implementation Blueprint | Bonus Bugfix / Structural Win |
|---:|---|---|---|---|
| **#1** | **`Float64` / `Float32` / `Float16.hashCode()` BitCast** (`core/hashable.cj:402,411,420,548,557,566,695,704,713`; `core/native.cj:12,15`; also `i32tof32`/`f32toi32`/`i64tof64`/`f642i64` stack-spills at `core/hashable.cj:103-120`) | Eliminates 1 `@FastNative` cross-DSO PLT call (`CJ_CORE_Float64ToHash` / `CJ_CORE_Float32ToHash`, **~10–18 cycles**) on **every** float `HashMap`/`HashSet` lookup (`normal` + `@local?` + `@local!`) | Mark `@Frozen` and replace `unsafe { CJ_CORE_Float64ToHash(this) }` with `Int64(this.toBits())` and `CJ_CORE_Float32ToHash(x)` with `Int64(Int32(x.toBits()))` (preserving sign-extension of `*(int32_t*)&x` -> `int64_t` in `core/native/math.c:109`!). Replace `f642i64`/`i64tof64` `CPointer(inout _src)` stack spills with `bitCast`. | Eliminates C11 strict-aliasing UB (`*(int64_t*)&x`) in `core/native/math.c:104,109`; lowers to single 1-cycle `vmovq %xmm0, %rax`. |
| **#2** | **`String.startsWith` & `String.endsWith` Zero-Pinning SIMD** (`core/string.cj:1897-1923, 1955-1983`; `core/native.cj:68`) | Eliminates **5 C/C++ calls** per invocation on prefixes/suffixes >= 32 B: **2 safepoint-capable `CJ_MCC_AcquireRawData` pins** + `CJ_CORE_StringMemcmp` + **2 `CJ_MCC_ReleaseRawData` unpins** (**~75–120 cycles**) | One-line unification with `@local!` (`core/string.cj:1935`): replace lines `1905-1922` with `compareBytes(this.myData, Int64(this.start), prefix.myData, Int64(prefix.start), strLen) == 0` (and `Int64(this.start) + distance` for `endsWith`), which already uses 128 B unrolled `vectorCompare32` SIMD (`core/string.cj:2335-2381`)! | Unblocks `@Frozen` inlining & removes ZGC page-pinning pressure on string prefix/suffix routing (HTTP paths, CLI flags, lexer tokens). |
| **#3** | **`StringWriter`, `ConsoleWriter` (`console` & `env`), and `JsonWriteBuffer` Zero-FFI Int/Float/Bool Formatting** (`io/string_writer.cj:77-181`, `console/console_writer.cj:200-246`, `env/console_writer.cj:202-248`, `unittest/common/json_write_buffer.cj:124-148`) | **Per `Int64`/`UInt64`**: eliminates **3 C/C++ calls** (`CJ_MCC_AcquireRawData` + `CJ_BUFFER_*Int64ToCPointer` + `ReleaseRawData`, **~90–140 cycles**). **Per `Float64`**: eliminates **6 C/C++ calls + `malloc` + `free`** (`CJ_CORE_Float64ToCPointer` + `strlen` + `AcquireRawData` + `memcpy` + `LibC.free` + `ReleaseRawData`, **~350–600 cycles**)! | Format integers directly into `outputBOS.outBuf` / `buffer_` / `_buffer` using pure-Cangjie 2-digit table (`calcNumLen` + `writeDigits64`, handling `Int64.Min` via wrapping `0u64 - UInt64(v)`). Format normal fixed-6 floats via `writeFloat64Fixed6` (`core/string_builder.cj:570-597,835-872`), falling back only on `abs(v) >= 1e16`. In `StringWriter.write(Bool)` (`:78-82,206-210`), write `unsafe { "true".rawData() }` instead of `"true".toArray()` heap allocation! | Fixes **signed overflow UB on `INT64_MIN`** in `core/native/string.c:59` (`abs((int)(item % 10))`) and removes all `io/string_writer.cj` active FFI calls. |
| **#4** | **`std.binary` `swapBytes()` + `std.core` `Endian.Platform` (100% Zero-FFI `std.binary`)** (`binary/binary.cj:131-133,193-195,255-257,450-457`; `core/endian.cj:19-37`) | Eliminates `@FastNative` `CJ_Bswap64`/`32`/`16` & `CJ_PlatformEndian` (**~10–16 cycles/call**) -> **1 CPU instruction (`bswap`/`rev`)** | Mark `swapBytes()` `@Frozen @OverflowWrapping` on `UInt64`/`Int64`/`UInt32`/`Int32`/`UInt16`/`Int16` and write standard shift-mask byte reversal (`(x >> 56) \| ((x >> 40) & 0xFF00) \| ...`), which LLVM `InstCombine`/`CodeGen` folds to `@llvm.bswap.i64/i32/i16` (`bswapq`/`bswapl`/`rolw $8` or `rev`). Implement `Endian.Platform` via `@Frozen` 2-byte `VArray` load (folds to constant `Little`). | **Makes `std.binary` 100% Zero-FFI**; deletes `core/native/endian.c`; fixes **2 real upstream bugs**: typo `O32_HOST_ORDER == PLATFORM_LITTLE_ENDIAN` (`endian.c:77`) and `CJ_Bswap*` being a no-op `#else return n` on big-endian (`endian.c:92,101,110`)! |
| **#5** | **`utf8RuneSize` Pure-Cangjie 64-Bit SWAR Non-Continuation Counter** (`core/string.cj:3566-3583`, `core/native.cj:71`) | Eliminates **3 C/C++ calls** (`CJ_MCC_AcquireRawData` + `CJ_CORE_StringSize` + `CJ_MCC_ReleaseRawData`, **~70–110 cycles** + ZGC array pinning) on every `String.toRuneArray()` / `runes()` / `count("")` for `size >= 32` | Pack 8 bytes at a time via `readWord` (`core/string.cj:2281`) and count non-continuation bytes (`(b & 0xC0) != 0x80`) in 64-bit SWAR: `let cont = ((w & 0x8080_8080_8080_8080u64) >> 7) & ((~w & 0x4040_4040_4040_4040u64) >> 6)` and subtract `(cont * 0x0101_0101_0101_0101u64) >> 56` from 8, plus scalar tail! Also fix `arrayGet` -> `arrayGetUnchecked` in the `< 32` loop (`core/string.cj:3570`). | Zero pinning, 8 bytes/iteration in ~4 ALU ops on all targets (including Wasm32 & `@local?`), 100% ZGC loop-safepoint safe. |
| **#6** | **`String.indexOf(Byte)` (>= 2 KiB) & `String.count` (1-Byte) Pure-Cangjie SIMD Loop + `std.io` Dead FFI Cleanup** (`core/string.cj:20-24,866-894,1079-1085`; `io/byte_buffer.cj:12-21`) | Eliminates **3 C/C++ calls** (`AcquireRawData` + `CJ_CORE_IndexOfByte` / `CJ_CORE_CountOfByte` + `ReleaseRawData`, **~65–100 cycles** + pinning) | Remove the `limit = i + 512` bailout in `indexOfFast` (`core/string.cj:871-887`) and unroll `vectorIndexByte32` 4x (128 B/iter, matching `blockDifference` at `:2335`) directly across the entire `RawArray<Byte>`; implement 1-byte `count` with `vectorIndexByte32` / SWAR byte-match popcount; delete the 2 dead `foreign` decls in `io/byte_buffer.cj:12-21`. | Eliminates `CJ_CORE_IndexOfByte` & `CJ_CORE_CountOfByte` completely across all of `stdlib`! |
| **#7** | **`String.split` & `String.replace` (`CJ_CORE_CountAndIndexString`) Zero-`malloc` Pure-Cangjie Substring Search** (`core/string.cj:1513-1565,3245-3283`; `core/string_common.cj:665-725`; `core/native.cj:80-92`) | Eliminates **6 C/C++ calls + off-heap C `malloc` + `LibC.free`** per multi-byte `split` / `replace` (`AcquireRawData` x2 + `CJ_CORE_CountAndIndexString` [`malloc`s `int64_t[]` in `string.c:225`] + `ReleaseRawData` x2 + `LibC.free`, **~300–550 cycles**)! | Mirror `splitOfByte` (`core/string.cj:3292`): cache the first 32 match offsets in stack `VArray<Int64, $32>` (zero heap allocation for <=33 segments!) using a pure-Cangjie `indexOfSubstring` helper driven by `vectorIndexByte32` on the rarest/first+last pattern byte + `compareBytes` verification. Use the same pure-Cangjie `indexOfSubstring` for `indexOf(String)`, `lastIndexOf(String)`, and `count(String)` (`core/string.cj:997,1088,3230-3232`). | Also speeds up `@local!` `String.split` (`core/string.cj:1145-1198`), which currently degrades to naive `O(n * m)` byte-by-byte nested loops! |
| **#8** | **`pow(Float64, Int64)` Pure-Cangjie `@Frozen` Iterative Squaring** (`math/math_funcs_cjnative.cj:744-746`, `math/native.cj:12`, `core/native/math.c:13-48`) | Eliminates 1 `@FastNative` FFI call + **up to 64 recursive C stack frames** (`CJ_CORE_FastPowerDoubleInt64(x, y / 2)` at `core/native/math.c:41`, **~30–180 cycles**) | Implement `@Frozen` pure-Cangjie IEEE-754 special-case checks (`y == 0`, `isNaN`, `+-0.0`, `+-Inf` via `toBits()`) + fast path `if (y >= Int64(Int32.Min) && y <= Int64(Int32.Max))` or branchless iterative exponentiation-by-squaring loop on `UInt64` magnitude. *(Together with Rank #1, **deletes `core/native/math.c` completely**!)* | Unblocks compile-time constant folding of `Float64 ** Int64` (e.g., `2.0 ** 0x3FE` inside `Float64.MinDenormal` at `core/hashable.cj:451`!). |
| **#9** | **`ArrayBlockingQueue` Bit-Packed `Array<AtomicUInt64>` Slot State (100% Zero-FFI `std.collection`)** (`collection/concurrent/array_blocking_queue.cj:20-30,57,75,95,107-109,313-438`) | Eliminates `@FastNative` `CjStdSyncState{Load,Store,Cas}` on **every** `add`/`tryAdd`/`remove`/`tryRemove` (**3–4 FFI calls per queue op = ~25–45 cycles**), plus `CjStdSyncStateInit` `malloc` & `~init()` `LibC.free`! | Replace `let state: CPointer<UInt8>` with `let state: Array<AtomicUInt64>` of length `(capacity + 7) >> 3`, packing 8 8-bit slot states per `AtomicUInt64` (`shift = (index & 7) << 3`; `load` via `(word.load() >> shift) & 0xFF`; `store`/`cas` via `compareAndSwap` loop on the 64-bit word) — avoiding `N` separate `AtomicUInt8` heap objects AND deleting `~init()`! | **Makes `std.collection` (`collection` + `collection.concurrent`) 100% Zero-FFI**, deletes `array_blocking_queue_ffi.c`, and **removes `ArrayBlockingQueue` from the GC finalizer list**! |
| **#10** | **`std.core` `print`/`println` Pure-Cangjie Stack Formatting + Dead Native File Purge** (`core/print.cj:160-290`; `core/native.cj:18,29-41`; `core/native/{wyhash.c,string_utf8.c}`) | Eliminates glibc `printf("%lld")` / `printf("%llu")` / `printf("%f")` / `CJ_CORE_FromCharToUtf8` overhead (**~120–300 cycles/call**) across 27 call sites in `core/print.cj` | Format `Int*`/`UInt*` (`writeDigits64`), `Bool`, `Rune` (`Rune.intoUtf8Array`), and normal `Float*` (`writeFloat64Fixed6`) into a stack `VArray<UInt8, $64>` (appending `b'
'` in-buffer so value + newline emit in **one** atomic `CJ_CORE_PrintUTF8` write instead of two separate `fwrite` calls in `print.c:150-154`!). Remove 0-caller `foreign func CJ_CORE_Wyhash` (`core/native.cj:18`). | **Deletes `core/native/wyhash.c` and `core/native/string_utf8.c`**, and makes `println(123)` emit value + `
` in a single atomic write! |

---

## 4 · Verification `CLAIM` Blocks

```
CLAIM: stdlib/libs/std/** contains exactly 429 foreign func declarations (374 unique C symbols: 188 @FastNative and 241 C2NStub-routed), 0 foreign var declarations, 587 direct in-package foreign call sites, 299 LibC.* wrapper call sites, and 317 @Intrinsic declarations (166 Zero-FFI LLVM IR + 151 Bucket-B runtime calls).
  METHOD: read
  EVIDENCE: /root/cj_build/wt_007_rt_int/stdlib/libs/std/std.cj:1-12 (full recursive lexer pass over all 512 .cj files across all 31 packages; cross-checked against /root/cj_build/wt_007_int/packages/codegen/src/IRBuilderIntrinsic.cj:16-199 and /root/cj_build/wt_007_int/llvm_passes/lib/CJRuntimeLowering.cpp:94-174)
```

```
CLAIM: Every non-@FastNative foreign func ("cj2c", 241 of 429 declarations) traverses CJ_MCC_C2NStub / CJ_MCC_C2NStubNoFP, which allocates a 240-byte stack frame, spills 12 GPRs (and 8 XMM registers when FP args/returns may exist), checks stack guard via CJ_CJThreadStackGuardGet, and executes MRT_C2N_Enter@PLT and MRT_C2N_Leave@PLT saferegion transitions around an indirect callq *%r12.
  METHOD: read
  EVIDENCE: /root/cj_build/wt_007_int/llvm_passes/lib/CJRuntimeLowering.cpp:1592-1621 and /root/cj_build/wt_007_rt_int/runtime/src/arch/x86_64_linux/C2NStub.S:16-292
```

```
CLAIM: Eliminating the 101 Bucket A foreign func declarations removes 100% of C-FFI from 5 std packages (std.binary, std.collection, std.convert, std.io, std.math) while std.crypto, std.sort, std.unicode, std.overflow, std.argopt, std.concurrent, std.database, and std.deriving already have 0 foreign func declarations and 0 runtime-call intrinsics today.
  METHOD: read
  EVIDENCE: /root/cj_build/wt_007_rt_int/stdlib/libs/std/binary/binary.cj:450-457, /root/cj_build/wt_007_rt_int/stdlib/libs/std/collection/concurrent/array_blocking_queue.cj:20-30, /root/cj_build/wt_007_rt_int/stdlib/libs/std/convert/formattable.cj:18-22, /root/cj_build/wt_007_rt_int/stdlib/libs/std/io/string_writer.cj:18-46, /root/cj_build/wt_007_rt_int/stdlib/libs/std/math/native.cj:12-107
```

```
CLAIM: String.startsWith and String.endsWith on non-local String still pin both arrays via CJ_MCC_AcquireRawData (SafepointCapable=true) and call CJ_CORE_StringMemcmp for lengths >= 32, even though the @local!/@local? overloads in the exact same file already use pure-Cangjie SIMD compareBytes (vectorCompare32).
  METHOD: read
  EVIDENCE: /root/cj_build/wt_007_rt_int/stdlib/libs/std/core/string.cj:1897-1950, /root/cj_build/wt_007_rt_int/stdlib/libs/std/core/string.cj:2251-2381, /root/cj_build/wt_007_int/llvm_passes/lib/CJRuntimeLowering.cpp:119
```

```
CLAIM: std.objectpool's CJ_Gettid executes a full Linux kernel syscall(SYS_gettid) on every ObjectPool.get() and ObjectPool.put() call rather than reading userspace ThreadLocalData.tid@56 or CJThread ID.
  METHOD: read
  EVIDENCE: /root/cj_build/wt_007_rt_int/stdlib/libs/std/objectpool/objectpool.cj:14-49 and /root/cj_build/wt_007_rt_int/stdlib/libs/std/objectpool/native/objectpool_ffi.c:36-47
```

---

## FALSIFIED

1. **Falsified Premise — "`std.crypto`, `std.sort`, and `std.unicode` cross C-FFI (e.g., into `openssl` / `zlib` / C sorting or ICU helpers)"**:
   - **Ground Truth**: `std.crypto` (`stdlib/libs/std/crypto/{crypto.cj,digest/cryptolib.cj,cipher/cipher.cj}`), `std.sort` (`stdlib/libs/std/sort/*.cj` — pure-Cangjie PDQSort/RadixSort/TimSort), and `std.unicode` (`stdlib/libs/std/unicode/unicode_extension.cj` — 3,705 LOC pure-Cangjie Unicode 13.0 tables) contain **0 `foreign func` declarations and 0 `@Intrinsic` declarations**. Furthermore, `PrepareOpenSSL.cmake` and `CANGJIE_ZLIB_SOURCE_DIR` in `stdlib/CMakeLists.txt:210-228` are **dead CMake hooks inside `stdlib`** left over from before `cangjie-stdx` was split out (`std.random` uses `clock_gettime`/`getentropy` in `random/native/random.c:18-48`, never OpenSSL).
2. **Falsified Premise — "`std.sync` and `std.reflect` have zero C-FFI because they declare 0 `foreign func`s"**:
   - **Ground Truth**: Both packages cross into C++ `cangjie-runtime` via **hidden `@Intrinsic -> CJ_MCC_*` lowering** (`IRBuilderIntrinsic.cj:25-126`): `std.reflect` has **87** `@Intrinsic`s in `reflect/intrinsic_cjnative.cj:15-284` (100% lowering to `CJ_MCC_*` via `CalleeSavedStub.S`), and `std.sync` uses **4** own `CJ_MCC_*` intrinsics (`sync/native.cj:13-23`) plus **9** `CJ_MCC_Mutex*`/`Monitor*` intrinsics in `core/reference_sync.cj:35-51`.
3. **Falsified Upstream Comment — "`pow(Float64, Int64)` must call C-FFI `CJ_CORE_FastPowerDoubleInt64` due to lack of LLVM support" (`math/math_funcs_cjnative.cj:736`)**:
   - **Ground Truth**: First, LLVM 23 natively supports `@llvm.powi.f64.i64(double, i64)` and `IRBuilderIntrinsic.cj:400-405` already parameterizes `llvm.powi` on both `[LLVMTypeOf(arg0), LLVMTypeOf(arg1)]`. Second, `CJ_CORE_FastPowerDoubleInt64` (`core/native/math.c:13-48`) isn't even calling `libm` — it is 35 lines of *recursive* C squaring that translates directly into a faster, non-recursive `@Frozen` pure-Cangjie loop.
4. **Falsified Upstream Assumption — "`String.hashCode()` and `Int64.toString()` / `Int64.parse()` still rely on C-FFI (`wyhash.c` / `snprintf` / `strtol`)"**:
   - **Ground Truth**: `String.hashCode()` (`core/string.cj:723`), `StringBuilder.append(Int64)` (`core/string_builder.cj:726-776`), `Int64.parse()` (`convert/parsable.cj:204-250`), and the Eisel-Lemire `Float64.parse()` fast path (`convert/parsable.cj:1356-1375`) were **already migrated to pure Cangjie**, leaving `CJ_CORE_Wyhash` (`core/native.cj:18`, `core/native/wyhash.c`) and `CJ_STRTOD` (`convert/parsable.cj:19`) as **0-caller dead C-FFI code** — while `io/string_writer.cj`, `console/console_writer.cj`, `env/console_writer.cj`, `core/print.cj`, and `core/hashable.cj` (`Float*.hashCode()`) were left behind still calling C!
5. **Latent Upstream C Bugs Uncovered by Audit (Fixed Automatically by Bucket A Elimination)**:
   - `core/native/endian.c:77`: `else if (O32_HOST_ORDER == PLATFORM_LITTLE_ENDIAN)` compares host byte-order union `0x03020100UL` against enum `2` instead of `O32_LITTLE_ENDIAN`, working only by accident via the final `else` branch.
   - `core/native/endian.c:88-112` vs `binary/binary.cj:131,193,255`: `CJ_Bswap{64,32,16}` is compiled as `#if BYTE_ORDER == LITTLE_ENDIAN return bswap_64(n); #else return n;`, violating `SwapEndianOrder.swapBytes()` ("reverse the byte order of T") on any big-endian target.
   - `core/native/string.c:59`: `CJ_BUFFER_Int64ToCPointer` computes `abs((int)(item % 10))`, narrow-casting before `abs` and relying on two's-complement signed `int` behavior rather than unsigned magnitude extraction.
   - `core/native/math.c:104,109`: `CJ_CORE_Float64ToHash` / `CJ_CORE_Float32ToHash` dereference type-punning pointers `*(int64_t*)&x` / `*(int32_t*)&x` (strict-aliasing UB in C11/C17).

