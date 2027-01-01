#!/usr/bin/env bash
# Cross-platform L0 substrate contract and compile gate.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${CANGJIE_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME}}"
CJC="${CJC:-${SDK_DIR}/bin/cjc}"
CLANG="${CLANG:-${SDK_DIR}/third_party/llvm/bin/clang}"
export CANGJIE_HOME="${CANGJIE_HOME:-${SDK_DIR}}"
export LD_LIBRARY_PATH="${SDK_DIR}/runtime/lib/linux_x86_64_cjnative:${SDK_DIR}/lib/linux_x86_64_cjnative:${SDK_DIR}/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

fail() { printf 'XPLAT_L0_CONTRACT FAIL: %s\n' "$1" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "missing tool: $1"; }
need "$CJC"
need "$CLANG"

ASM_DIR="$ROOT_DIR/packages/rt_asm/src"
SYS_DIR="$ROOT_DIR/packages/rt_sys/src"

# Contract regression guards: fail when an ABI constant, section,
# register convention, or symbol-prefix invariant is changed.
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/syscall_linux.cj" || fail 'Linux syscall gate missing'
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/futex.cj" || fail 'Linux futex gate missing'
grep -Fq '@When[os == "Linux" || env == "ohos"]' "$SYS_DIR/poller.cj" || fail 'Linux poller gate missing'
grep -Fq '@When[os == "macOS"]' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin target gate missing'
grep -Fq '@When[os == "Windows"]' "$SYS_DIR/platform_windows.cj" || fail 'Windows target gate missing'
grep -Fq '.section __TEXT,__text' "$ASM_DIR/asm/00_x86_64.cj" || fail 'Darwin x86 Mach-O text section missing'
grep -Fq '.section __TEXT,__text' "$ASM_DIR/asm/aarch64.cj" || fail 'Darwin arm64 Mach-O text section missing'
grep -Fq '_\name:' "$ASM_DIR/asm/00_x86_64.cj" || fail 'Darwin x86 underscore prefix missing'
grep -Fq 'A64Func cj_ctx_swap' "$ASM_DIR/asm/aarch64.cj" && grep -Fxq '_\name:' "$ASM_DIR/asm/00_context.cj" || fail 'Darwin arm64 underscore prefix missing'
grep -Fq '%gs:0x30, %rax' "$ASM_DIR/asm/x86_64_win.cj" || fail 'Win64 TEB TLS base inline-asm invariant missing'
grep -Eq '^[[:space:]]+subq[[:space:]]+\$32' "$ASM_DIR/asm/x86_64_win.cj" || fail 'Win64 shadow-space invariant missing'
grep -Fq 'WIN_ERROR_TIMEOUT: Int32 = 1460i32' "$SYS_DIR/platform_windows.cj" || fail 'Win64 timeout constant invariant missing'
grep -Fq 'VMEM_MAP_ANONYMOUS: Int32 = 0x1000i32' "$SYS_DIR/platform_darwin.cj" || fail 'Darwin MAP_ANON constant invariant missing'

# Linux syscall numbers must stay out of the Darwin and Windows PAL.
if grep -lE 'SYS_NR_|sysSyscall[0-6]' "$SYS_DIR"/platform_darwin.cj "$SYS_DIR"/darwin_*.cj "$SYS_DIR"/platform_windows.cj; then
    fail 'Linux syscall number used in a non-Linux PAL file'
fi

# Dead Mach VM declarations must stay out of the Darwin PAL.
if grep -lE '\b(mach_vm_remap|vm_remap|vm_allocate|vm_deallocate|vm_protect|task_self_trap|DARWIN_VM_FLAGS_[A-Z]+|DARWIN_VM_INHERIT_COPY|DARWIN_KERN_SUCCESS)\b' "$SYS_DIR"/platform_darwin.cj "$SYS_DIR"/darwin_*.cj; then
    fail 'dead Mach VM declaration used in a Darwin PAL file'
fi

# Blocking ABI/PAL regression guards.
grep -Eq '^[[:space:]]+subq[[:space:]]+\$32, %rdx' "$ASM_DIR/asm/x86_64_win.cj" || fail 'Win64 context entry alignment reserve missing'
grep -Eq '^[[:space:]]+subq[[:space:]]+\$32, %rsp' "$ASM_DIR/asm/x86_64_win.cj" || fail 'Win64 trampoline shadow-space reserve missing'
grep -Fq 'Entry RSP is 0 mod 16' "$ASM_DIR/asm/x86_64_win.cj" || fail 'Win64 trampoline alignment proof comment missing'
grep -Fq 'WIN_INVALID_HANDLE_VALUE: UInt64 = 0xffffffffffffffffu64' "$SYS_DIR/platform_windows.cj" || fail 'Win64 INVALID_HANDLE_VALUE sentinel missing'
grep -Fq 'CreateIoCompletionPort(WIN_INVALID_HANDLE_VALUE' "$SYS_DIR/platform_windows.cj" || fail 'Win64 IOCP INVALID_HANDLE_VALUE use missing'
grep -Fq 'handle > WIN_MAX_SIGNED_HANDLE' "$SYS_DIR/platform_windows.cj" || fail 'Win64 IOCP handle bound missing'
grep -Fq 'let kq = unsafe { kqueue() }' "$SYS_DIR/darwin_poller.cj" || fail 'Darwin kqueue result capture missing'
grep -Fq 'return if (r == -1i32) { sysDarwinErrno() }' "$SYS_DIR/darwin_poller.cj" || fail 'Darwin errno normalization missing'
grep -Fq 'let r = unsafe { kevent(kq' "$SYS_DIR/darwin_poller.cj" || fail 'Darwin kevent result capture missing'
darwin_x28_restore_line="$(grep -nF 'ldr x28,      [sp, #0xf0]' "$ASM_DIR/asm/aarch64.cj" | cut -d: -f1)"
darwin_fp_restore_line="$(grep -nF 'ldp x29, x30, [sp, #0x00]' "$ASM_DIR/asm/aarch64.cj" | cut -d: -f1)"
[[ -n "$darwin_x28_restore_line" && -n "$darwin_fp_restore_line" &&
    "$darwin_x28_restore_line" -lt "$darwin_fp_restore_line" ]] ||
    fail 'Darwin caller x29/x30 restore order missing'
if grep -Fq 'ldp x28, x29, [sp, #0xf0]' "$ASM_DIR/asm/aarch64.cj"; then
    fail 'Darwin temporary safepoint x29 restore regression'
fi

# Check the platform-specific ABI bodies.
x64="$ASM_DIR/asm/x86_64.cj"
a64="$ASM_DIR/asm/aarch64.cj"
grep -Fxq '    syscall' "$x64" || fail 'x86 syscall missing'
grep -Fq 'movq %r8,  %r10' "$x64" || fail 'x86 syscall r10 missing'
grep -Fq 'svc #0' "$a64" || fail 'AArch64 svc missing'
grep -Fq 'LeafOp  cj_cpu_pause, pause' "$x64" || fail 'x86 pause missing'
[[ "$(grep -A1 -E '^ +Leaf +cj_cpu_ticks$' "$x64")" == *rdtsc ]] || fail 'x86 rdtsc missing'
grep -Eq 'movq +%fs:0, ' "$ASM_DIR/asm/00_x86_64.cj" || fail 'Linux FS TLS missing'
grep -Fq 'LeafOp  cj_read_sp, leaq 8(%rsp), %rax' "$x64" || fail 'x86 readSp caller-SP contract missing'
TEST_DIR="$ROOT_DIR/packages/rt_sync/tests"
grep -Fq 'func testAsmSyncHookCallArgumentPassing' "$TEST_DIR/rt_sync_test.cj" || fail 'sync hook argument-passing live test missing'
grep -Fq 'asmSyncHookCall(0u64, 0x1111u64, 0x2222u64, 0x3333u64)' "$TEST_DIR/rt_sync_test.cj" || fail 'sync hook exact-argument test call missing'

leaf_symbols=(
    'cj_set_safepoint_handler' 'cj_read_sp' 'cj_read_fp'
    'cj_tls_base' 'cj_get_managed_tls' 'cj_cpu_pause' 'cj_cpu_ticks'
    'cj_rt_root_slot' 'cj_atomic_load_u32' 'cj_atomic_store_u32'
    'cj_atomic_cas_u32' 'cj_atomic_xchg_u32' 'cj_atomic_fetch_add_u32'
    'cj_atomic_fetch_or_u32' 'cj_atomic_fetch_and_u32' 'cj_atomic_load_u64'
    'cj_atomic_store_u64' 'cj_atomic_cas_u64' 'cj_atomic_xchg_u64'
    'cj_atomic_fetch_add_u64' 'cj_atomic_fetch_or_u64' 'cj_atomic_fetch_and_u64'
    'cj_atomic_fence_acq' 'cj_atomic_fence_rel' 'cj_atomic_fence_seqcst'
    'cj_sync_hook_call' 'cj_sync_set_hooks' 'cj_sched_hook_call' 'cj_sched_set_hooks'
    'cj_api_hook_call' 'cj_api_set_hooks' 'cj_call_fn3' 'cj_call_fn3_with_tls'
    '__atomic_load_2' '__atomic_load_4' '__atomic_load_8' '__atomic_store_2'
    '__atomic_store_4' '__atomic_store_8' '__atomic_fetch_or_2' '__atomic_fetch_and_2'
)
# Existing ABI entry points still serve external and indirect callers.
# Check the combined platform object before ABI renaming or localization.
NM="$SDK_DIR/third_party/llvm/bin/llvm-nm"
need "$NM"
OBJDUMP="$SDK_DIR/third_party/llvm/bin/llvm-objdump"
need "$OBJDUMP"

declare -a MATRIX=(
    'linux-x86_64|x86_64-unknown-linux-gnu|x86_64.cj'
    'linux-aarch64|aarch64-unknown-linux-gnu|aarch64.cj'
    'darwin-x64|x86_64-apple-darwin|x86_64.cj'
    'darwin-arm64|aarch64-apple-darwin|aarch64.cj'
    'windows-x64|x86_64-w64-mingw32|x86_64_win.cj'
)

for row in "${MATRIX[@]}"; do
    IFS='|' read -r name target asm <<< "$row"
    out="$(mktemp -d "/tmp/cjcj-xplat-l0.${name}.XXXXXX")"
    CANGJIE_HOME="${CANGJIE_HOME:?}" bash "$ROOT_DIR/scripts/build_script.sh" global-asm SOURCE="$ASM_DIR/asm/$asm" OUTPUT="$out/rt_asm.o" CLANG="$CLANG" \
        LAYOUT=ON PACKAGE_IR=ON ARCH="${target%%-*}" OS="${name%%-*}" TRIPLE="$target"
    "$NM" -gj --defined-only "$out/rt_asm.o" > "$out/symbols"
    prefix=""
    required=("${leaf_symbols[@]}")
    if [[ "$name" == darwin-* ]]; then
        prefix="_"
        required+=(cj_rt_root_slots_bss)
    fi
    if [[ "$name" == linux-* ]]; then
        required+=(cj_sys_syscall6)
    elif grep -Eq '^_?cj_sys_syscall6$' "$out/symbols"; then
        fail "$name must not define a Linux syscall entry"
    fi
    for leaf in "${required[@]}"; do
        [[ $(grep -Fxc "$prefix$leaf" "$out/symbols") == 1 ]] || fail "$name expected exactly one $prefix$leaf"
    done
    if [[ "$name" == windows-x64 ]]; then
        # The registers come from numbered macros, so check the emitted code.
        "$OBJDUMP" -d --no-show-raw-insn --disassemble-symbols=cj_ctx_swap "$out/rt_asm.o" > "$out/swap"
        for xmm in 6 7 8 9 10 11 12 13 14 15; do
            grep -Eq "mov[a-z]+[[:space:]]+%xmm${xmm}, .*\\(" "$out/swap" &&
                grep -Eq "mov[a-z]+[[:space:]]+[^%]*\\(.*\\), %xmm${xmm}\$" "$out/swap" ||
                fail "Win64 XMM${xmm} save/restore invariant missing"
        done
    fi
    "$NM" -uj "$out/rt_asm.o" > "$out/undefined"
    if grep -E '^_?__(atomic_|aarch64_)' "$out/undefined"; then
        fail "$name requires external atomic support"
    fi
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
    rm -rf "$out"
    printf 'XPLAT_L0 target=%s assembly=PASS rt_asm=PASS rt_sys=PASS rt_mem=PASS rt_obj=PASS\n' "$name"
done

printf 'XPLAT_L0_CONTRACT PASS targets=5 guards=PASS\n'
