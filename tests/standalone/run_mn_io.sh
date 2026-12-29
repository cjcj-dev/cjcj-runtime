#!/usr/bin/env bash
# Linux integration checks on a host with io_uring and strace.
set -euo pipefail
: "${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
sdk_runtime="$CANGJIE_HOME/runtime/lib/linux_$(uname -m)_cjnative"
runtime="${1:-$sdk_runtime}"
test -s "$runtime/libcangjie-runtime.so"
tests="$(cd "$(dirname "$0")" && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
"$CANGJIE_HOME/bin/cjc" -O2 "$tests/fixtures/mn_socket.cj" -o "$build/socket"
export LD_LIBRARY_PATH="$runtime:$sdk_runtime:$CANGJIE_HOME/lib/linux_$(uname -m)_cjnative:$CANGJIE_HOME/third_party/llvm/lib"
unset CJCJ_SCHED_MODE
export cjProcessorNum=4
trace="$build/trace"
trace_socket() {
    local mode="$1"
    shift
    CJCJ_IO_URING="$mode" timeout 90 strace -qq -f -o "$trace" \
        -e trace=io_uring_setup,io_uring_enter "$@" "$build/socket"
}

trace_socket 0
[[ ! -s "$trace" ]]
trace_socket auto
if grep -q 'io_uring_enter(' "$trace"; then exit 1; fi
for err in EPERM ENOSYS; do
    trace_socket 1 -e "inject=io_uring_setup:error=$err"
    grep -q "$err" "$trace"
    if grep -q 'io_uring_enter(' "$trace"; then exit 1; fi
done

# The two-entry probe is closed before the workers create persistent
# rings. strace can split setup across unfinished and resumed lines.
trace_socket 1
awk '
    /io_uring_setup\(1024,/ { creating[$1] = 1 }
    /io_uring_setup/ && creating[$1] && $(NF-1) == "=" && $NF >= 0 {
        owner[$NF] = $1
        delete creating[$1]
        setups++
    }
    /io_uring_enter\(/ {
        split($2, fields, /[(,]/)
        if (owner[fields[2]] != $1) { print "Wrong issuer", $0; bad++ }
        enters++
    }
    END {
        print "worker rings=" setups, "enters=" enters, "wrong issuer=" bad+0
        if (setups < 1 || enters < 1000 || bad) exit 1
    }
' "$trace"
