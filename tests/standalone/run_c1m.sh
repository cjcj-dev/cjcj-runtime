#!/usr/bin/env bash
# Linux M:N. Leave RLIMIT_NOFILE high for real high-fd epoll tests. Allow
# ~12 GiB of free memory (including page tables) for the million-task run.
set -euo pipefail
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
target="linux_$(uname -m)_cjnative"
runtime="${1:?Pass the directory containing libcangjie-runtime.so}"
test -s "$runtime/libcangjie-runtime.so"
tests="$(cd "$(dirname "$0")" && pwd)"
build="$(mktemp -d)"
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then kill -KILL "$pid" 2>/dev/null || true; fi
    rm -rf "$build"
}
trap cleanup EXIT

for name in fd stack fanout; do
    "$sdk/bin/cjc" -O2 -L"$runtime" "$tests/fixtures/c1m_$name.cj" -o "$build/$name"
done
export LD_LIBRARY_PATH="$runtime:$sdk/runtime/lib/$target:$sdk/lib/$target:$sdk/third_party/llvm/lib"
unset CJCJ_SCHED_MODE CJCJ_STACK_GUARD
export cjProcessorNum=8 cjHeapSize=8GB CJCJ_IO_URING=0
timeout 60 "$build/fd" </dev/null
for kb in 8 16; do
    CJCJ_COSTACK_KB="$kb" timeout 60 "$build/stack"
done
CJCJ_STACK_GUARD=1 timeout 60 "$build/stack"

for count in 200000 1000000; do
    echo "fanout=$count"
    CJCJ_COSTACK_KB=8 "$build/fanout" "$count" &
    pid=$!
    deadline=$((SECONDS + 420))
    for phase in initial parked drained; do
        until grep -qs '^State:.*T (stopped)' "/proc/$pid/status"; do
            if ! kill -0 "$pid" 2>/dev/null; then
                wait "$pid" || exit $?
                echo "Missing $phase checkpoint" >&2
                exit 1
            fi
            (( SECONDS < deadline )) || { echo "Timeout at $phase" >&2; exit 1; }
            sleep .05
        done
        maps=$(wc -l <"/proc/$pid/maps")
        echo "$phase VMAs=$maps"
        grep -E '^(VmRSS|VmPTE|VmSize|Threads):' "/proc/$pid/status"
        size=$(awk '/^VmSize:/ {print $2}' "/proc/$pid/status")
        case "$phase" in
            initial) base_maps=$maps; base_size=$size ;;
            parked) (( maps - base_maps < 1024 )) ;;
            # Bound residual slots by the four cached tasks per P, each
            # potentially in a separate arena, plus worker and heap mappings.
            drained) (( size - base_size < 32 * 1024 * 1024 )) ;;
        esac
        kill -CONT "$pid"
    done
    wait "$pid"
    pid=""
done

# Exercise the epoll path separately, with one real Linux eventfd per task.
limit=$(ulimit -n)
for count in 100000 1000000; do
    if [[ "$limit" == unlimited ]] || (( limit > count + 64 )); then
        timeout 420 "$build/fd" "$count"
    else
        echo "Skipping $count simultaneous eventfds with RLIMIT_NOFILE=$limit"
    fi
done
