#!/usr/bin/env bash
# Wave 13 Track D: cross-platform L0 substrate contract and compile gate.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CANGJIE_SDK_DIR:-/root/cj_build/bench_v008/sdk_v008/cangjie}"
CJC="${CJC:-/root/cj_build/wt_008_fix_freestanding_rtmem/target/release/bin/cjc}"
CLANG="${CLANG:-${SDK_DIR}/third_party/llvm/bin/clang}"
export CANGJIE_HOME="${CANGJIE_HOME:-${SDK_DIR}}"
export LD_LIBRARY_PATH="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative:${SDK_DIR}/third_party/llvm/lib:${LD_LIBRARY_PATH:-}"

fail() { printf 'XPLAT_L0_CONTRACT FAIL: %s\n' "$1" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "missing tool: $1"; }
need "$CJC"
need "$CLANG"

ASM_DIR="$ROOT_DIR/packages/rt_asm/src"
SYS_DIR="$ROOT_DIR/packages/rt_sys/src"

# Surgical R2G guards: these intentionally fail when an ABI constant, section,
# register convention, or symbol-prefix invariant is changed.
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/syscall_linux.cj" || fail 'Linux syscall gate missing'
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/futex.cj" || fail 'Linux futex gate missing'
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/poller.cj" || fail 'Linux poller gate missing'
grep -Fq '@When[os == "macOS"]' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin target gate missing'
grep -Fq '@When[os == "Windows"]' "$SYS_DIR/platform_windows.cj" || fail 'Windows target gate missing'
grep -Fq '.section __TEXT,__text' "$ASM_DIR/x86_64_darwin.S" || fail 'Darwin x86 Mach-O text section missing'
grep -Fq '.section __TEXT,__text' "$ASM_DIR/aarch64_darwin.S" || fail 'Darwin arm64 Mach-O text section missing'
grep -Fq '_cj_ctx_swap' "$ASM_DIR/x86_64_darwin.S" || fail 'Darwin x86 underscore prefix missing'
grep -Fq '_cj_ctx_swap' "$ASM_DIR/aarch64_darwin.S" || fail 'Darwin arm64 underscore prefix missing'
grep -Fq 'qword ptr gs:[0x30]' "$ASM_DIR/rt_asm.cj" || fail 'Win64 TEB TLS base inline-asm invariant missing'
grep -Fq 'subq $32' "$ASM_DIR/x86_64_win.S" || fail 'Win64 shadow-space invariant missing'
for xmm in 6 7 8 9 10 11 12 13 14 15; do
    grep -Fq "xmm${xmm}" "$ASM_DIR/x86_64_win.S" || fail "Win64 XMM${xmm} save/restore invariant missing"
done
grep -Fq 'WIN_ERROR_TIMEOUT: Int32 = 1460i32' "$SYS_DIR/platform_windows.cj" || fail 'Win64 timeout constant R2G missing'
grep -Fq 'VMEM_MAP_ANONYMOUS: Int32 = 0x1000i32' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin MAP_ANON constant R2G missing'

# Blocking ABI/PAL regression guards.
grep -Fq 'subq $32, %rdx' "$ASM_DIR/x86_64_win.S" || fail 'Win64 context entry alignment reserve missing'
grep -Fq 'subq $32, %rsp' "$ASM_DIR/x86_64_win.S" || fail 'Win64 trampoline shadow-space reserve missing'
grep -Fq 'Entry RSP is 0 mod 16' "$ASM_DIR/x86_64_win.S" || fail 'Win64 trampoline alignment proof comment missing'
grep -Fq 'WIN_INVALID_HANDLE_VALUE: UInt64 = 0xffffffffffffffffu64' "$SYS_DIR/platform_windows.cj" || fail 'Win64 INVALID_HANDLE_VALUE sentinel missing'
grep -Fq 'CreateIoCompletionPort(WIN_INVALID_HANDLE_VALUE' "$SYS_DIR/platform_windows.cj" || fail 'Win64 IOCP INVALID_HANDLE_VALUE use missing'
grep -Fq 'handle > WIN_MAX_SIGNED_HANDLE' "$SYS_DIR/platform_windows.cj" || fail 'Win64 IOCP handle bound missing'
grep -Fq 'let r = unsafe { kqueue() }' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin kqueue result capture missing'
grep -Fq 'return if (r == -1i32) { sysDarwinErrno() }' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin errno normalization missing'
grep -Fq 'let r = unsafe { kevent(kq' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin kevent result capture missing'
darwin_x28_restore_line="$(grep -nF 'ldr x28, [sp, #0xf0]' "$ASM_DIR/aarch64_darwin.S" | cut -d: -f1)"
darwin_fp_restore_line="$(grep -nF 'ldp x29, x30, [sp, #0x00]' "$ASM_DIR/aarch64_darwin.S" | cut -d: -f1)"
[[ -n "$darwin_x28_restore_line" && -n "$darwin_fp_restore_line" &&
    "$darwin_x28_restore_line" -lt "$darwin_fp_restore_line" ]] ||
    fail 'Darwin caller x29/x30 restore order missing'
if grep -Fq 'ldp x28, x29, [sp, #0xf0]' "$ASM_DIR/aarch64_darwin.S"; then
    fail 'Darwin temporary safepoint x29 restore regression'
fi

# Inline-assembly migration guards. These are deliberately exact enough that a
# register constraint or instruction mutation fails before any target build.
grep -Fq 'asm!("syscall"' "$ASM_DIR/rt_asm.cj" || fail 'x86 syscall inline asm missing'
grep -Fq 'a3 = in("r10") a3' "$ASM_DIR/rt_asm.cj" || fail 'x86 syscall r10 constraint missing'
grep -Fq 'asm!("svc #0"' "$ASM_DIR/rt_asm.cj" || fail 'AArch64 svc inline asm missing'
grep -Fq 'asm!("pause"' "$ASM_DIR/rt_asm.cj" || fail 'x86 pause inline asm missing'
grep -Fq 'asm!("rdtsc"' "$ASM_DIR/rt_asm.cj" || fail 'x86 rdtsc inline asm missing'
grep -Fq 'qword ptr fs:[0]' "$ASM_DIR/rt_asm.cj" || fail 'Linux FS TLS inline asm missing'
grep -Fq 'qword ptr gs:[0x30]' "$ASM_DIR/rt_asm.cj" || fail 'Win64 GS TLS inline asm missing'
grep -Fq 'lock cmpxchg [{ptr}], {desired}' "$ASM_DIR/rt_asm.cj" || fail 'x86 CAS inline asm missing'
grep -Fq 'options(nostack), clobber_abi("C"))' "$ASM_DIR/rt_asm.cj" || fail 'syscall clobber ABI missing'
grep -Fq 'arg0 = inout("rdi") arg0 => _' "$ASM_DIR/rt_asm.cj" || fail 'x86 sync hook arg0 ABI binding missing'
grep -Fq 'arg1 = inout("rsi") arg1 => _' "$ASM_DIR/rt_asm.cj" || fail 'x86 sync hook arg1 ABI binding missing'
grep -Fq 'arg2 = inout("rdx") arg2 => _' "$ASM_DIR/rt_asm.cj" || fail 'x86 sync hook arg2 ABI binding missing'
grep -Fq 'arg0 = inout("x0") arg0 => result' "$ASM_DIR/rt_asm.cj" || fail 'AArch64 sync hook arg0 ABI binding missing'
grep -Fq 'fnPtr = inout("x9") fnPtr => _' "$ASM_DIR/rt_asm.cj" || fail 'AArch64 sync hook fnPtr clobber binding missing'
grep -Fq 'out("x9") _' "$ASM_DIR/rt_asm.cj" || fail 'AArch64 scratch register constraint missing'
grep -Fq 'lea {out}, [rsp + 8]' "$ASM_DIR/rt_asm.cj" || fail 'x86 readSp caller-SP contract missing'
if grep -Fq 'var mask = !val' "$ASM_DIR/rt_asm.cj"; then
    fail 'Darwin fetch_and still complements val'
fi
TEST_DIR="$ROOT_DIR/packages/rt_sync/tests"
grep -Fq 'func testAsmSyncHookCallArgumentPassing' "$TEST_DIR/rt_sync_test.cj" || fail 'sync hook argument-passing live test missing'
grep -Fq 'asmSyncHookCall(0u64, 0x1111u64, 0x2222u64, 0x3333u64)' "$TEST_DIR/rt_sync_test.cj" || fail 'sync hook exact-argument test call missing'

leaf_symbols=(
    'cj_sys_syscall6' 'cj_set_safepoint_handler' 'cj_read_sp' 'cj_read_fp'
    'cj_tls_base' 'cj_get_managed_tls' 'cj_cpu_pause' 'cj_cpu_ticks'
    'cj_rt_root_slot' 'cj_atomic_load_u32' 'cj_atomic_store_u32'
    'cj_atomic_cas_u32' 'cj_atomic_xchg_u32' 'cj_atomic_fetch_add_u32'
    'cj_atomic_fetch_or_u32' 'cj_atomic_fetch_and_u32' 'cj_atomic_load_u64'
    'cj_atomic_store_u64' 'cj_atomic_cas_u64' 'cj_atomic_xchg_u64'
    'cj_atomic_fetch_add_u64' 'cj_atomic_fetch_or_u64' 'cj_atomic_fetch_and_u64'
    'cj_atomic_fence_acq' 'cj_atomic_fence_rel' 'cj_atomic_fence_seqcst'
    'cj_sync_hook_call' 'cj_sync_set_hooks'
)
for leaf in "${leaf_symbols[@]}"; do
    if rg -n "(^|[[:space:]])_?${leaf}:" "$ASM_DIR"/*.S >/dev/null; then
        fail "migrated leaf symbol remains in .S: ${leaf}"
    fi
done

declare -a MATRIX=(
    'linux-x86_64|x86_64-unknown-linux-gnu|x86_64.S'
    'linux-aarch64|aarch64-unknown-linux-gnu|aarch64.S'
    'darwin-x64|x86_64-apple-darwin|x86_64_darwin.S'
    'darwin-arm64|aarch64-apple-darwin|aarch64_darwin.S'
    'windows-x64|x86_64-w64-mingw32|x86_64_win.S'
)

for row in "${MATRIX[@]}"; do
    IFS='|' read -r name target asm <<< "$row"
    out="$(mktemp -d "/tmp/cjcj-xplat-l0.${name}.XXXXXX")"
    "$CLANG" --target="$target" -Wall -Werror -c "$ASM_DIR/$asm" -o "$out/rt_asm.o"
    "$CJC" --freestanding --target="$target" -Woff unused -O2 \
        -p "$ASM_DIR" --output-type=staticlib -o "$out/librt_asm.a"
    "$CJC" --freestanding --target="$target" -Woff unused -O2 \
        -p "$SYS_DIR" --import-path "$out" --output-type=staticlib -o "$out/librt_sys.a"
    "$CJC" --freestanding --target="$target" -Woff unused -O2 \
        -p "$ROOT_DIR/packages/rt_mem/src" --import-path "$out" \
        --output-type=staticlib -o "$out/librt_mem.a"
    "$CJC" --freestanding --target="$target" -Woff unused -O2 \
        -p "$ROOT_DIR/packages/rt_obj" --import-path "$out" \
        --output-type=staticlib -o "$out/librt_obj.a"
    printf 'XPLAT_L0 target=%s assembly=PASS rt_asm=PASS rt_sys=PASS rt_mem=PASS rt_obj=PASS\n' "$name"
done

printf 'XPLAT_L0_CONTRACT PASS targets=5 r2g=PASS\n'
