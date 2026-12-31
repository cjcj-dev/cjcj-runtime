#!/usr/bin/env bash
# Linux x86_64. Set CANGJIE_HOME to the SDK and optionally pass the
# linux-x64 build directory from scripts/verify_all.sh to reuse its archive.
set -euo pipefail
export LC_ALL=C
unset CJCJ_IO_URING
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the freestanding SDK}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
build="${1:-$work/build}"
if [[ $# == 0 ]]; then
    bash "$root/scripts/build_standalone.sh" --sdk "$sdk" --platform linux-x64 --build-dir "$build"
fi

# Link the freestanding @C entry directly to the runtime under test.
testbin="$work/uring"
"$sdk/bin/cjc" --freestanding -O2 --import-path "$build/target" --output-type=staticlib \
    "$root/packages/rt_net/tests/rt_iouring_test.cj" -o "$work/libtest.a"
"$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main=uringTestMain,--gc-sections \
    "$work/libtest.a" "$build/lib/linux_x86_64_cjnative/libcangjie-runtime.a" -lpthread -o "$testbin"

trace="$work/trace"
CJCJ_IO_URING=0 strace -qq -e io_uring_setup -o "$trace" "$testbin" 0
[[ ! -s "$trace" ]]
CJCJ_IO_URING=1 strace -qq -e io_uring_setup -o "$trace" "$testbin" 1
[[ "$(grep -c '^io_uring_setup(' "$trace")" == 1 ]]
for err in ENOSYS EPERM; do
    CJCJ_IO_URING=1 strace -qq -e io_uring_setup -o "$trace" \
        -e "inject=io_uring_setup:error=$err" "$testbin" 0
done
strace -qq -e io_uring_setup -o "$trace" -e inject=io_uring_setup:error=EINVAL:when=1 "$testbin" basic
strace -qq -e io_uring_setup -o "$trace" -e inject=io_uring_setup:error=EINVAL:when=1..2 "$testbin" coop
strace -qq -e io_uring_setup -o "$trace" -e inject=io_uring_setup:error=EINVAL:when=1..3 "$testbin" zero
strace -qq -e io_uring_register -o "$trace" -e inject=io_uring_register:error=EINVAL "$testbin" no-buffers
strace -qq -e io_uring_enter -o "$trace" -e inject=io_uring_enter:error=EINTR:when=1 "$testbin" retry
[[ "$(grep -c '^io_uring_enter(' "$trace")" == 2 ]]
echo "PASS probe, environment, denial, multi-tier EINVAL fallback (DEFER->COOP_SINGLE->COOP->basic) and interrupted submission"
timeout 60 "$testbin"
echo "PASS ABI, hooks, saferegions, timer, 1000 NOPs, TCP accept/poll, 10000 HTTP echoes, 64 multishot receives, fixed buffers, 4-shard Per-P SO_REUSEPORT echo and cancel"

# Alternate modes for five runs each and report the median without tracing.
for ((trial=0; trial<5; trial++)); do
    for mode in uring ppoll multi; do
        timeout 60 "$testbin" "$mode" > "$work/time"
        paste -sd ' ' "$work/time" >> "$work/$mode.times"
    done
done
read -r m_requests m_ns < <(sort -k2,2n "$work/multi.times" | sed -n 3p)
awk -v n="$m_requests" -v ns="$m_ns" 'BEGIN {
    printf "perp_4shard_fixed requests=%d median_ns=%d RPS=%.3f\n", n, ns, n*1e9/ns
}'

# Count actual calls on an identical replay,
# excluding setup, warmup, timing and teardown. Each request includes one
# client sendto and recvfrom. Report server I/O separately from gettid in
# the standalone saferegion path. Reject any unexpected syscall mix.
for mode in uring ppoll; do
    read -r requests ns < <(sort -k2,2n "$work/$mode.times" | sed -n 3p)
    timeout 120 strace -qq -s 0 -o "$trace" "$testbin" "$mode" > "$work/replay"
    [[ "$(head -1 "$work/replay")" == "$requests" ]]
    awk -v name="$mode" -v n="$requests" -v ns="$ns" '
        /^clock_gettime\(CLOCK_MONOTONIC,/ { clocks++; next }
        clocks == 1 {
            total++
            if (/^gettid\(/) tids++
            else if (/^io_uring_enter\(/) enters++
            else if (/^ppoll\(/) polls++
            else if (/^sendto\(/) sends++
            else if (/^recvfrom\(/) recvs++
            else { print "Unexpected syscall", $0; exit 1 }
        }
        END {
            batches = n / 128
            ring = name == "uring"
            if (clocks != 2 || sends != n*(ring ? 1 : 2) || recvs != sends ||
                enters != (ring ? 2*batches : 0) || polls != (ring ? 0 : batches)) exit 1
            server = total - 2*n
            printf "%s requests=%d median_ns=%d RPS=%.3f server_io_calls=%d server_io/req=%.8f server_syscalls/req=%.8f total_syscalls/req=%.8f\n",
                name, n, ns, n*1e9/ns, server-tids, (server-tids)/n, server/n, total/n
        }
    ' "$trace"
done
