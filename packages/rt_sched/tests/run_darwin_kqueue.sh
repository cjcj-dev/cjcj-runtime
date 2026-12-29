#!/usr/bin/env bash
# Compile Apple branches to LLVM IR, then run the logic with Linux codegen
# and a recording kevent implementation. Requires the SDK, a static Linux
# toolchain for each architecture and qemu-user for the non-host binary.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
llvm="$sdk/third_party/llvm/bin"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
host="$(uname -m)"
for target in aarch64-apple-darwin x86_64-apple-darwin arm64-apple-ios11 \
        arm64-apple-ios11-simulator x86_64-apple-ios11-simulator; do
    arch="${target%%-*}"
    if [[ $arch == arm64 ]]; then arch=aarch64; fi
    mkdir "$build/$target"
    cd "$build/$target"
    for pkg in rt_asm rt_sys rt_mem rt_sched; do
        sources=("$root/packages/$pkg/src/"*.cj)
        if [[ $pkg == rt_sched ]]; then
            sources=("$root/packages/rt_sched/"*.cj "$root/packages/rt_sched/tests/darwin_kqueue_test.cj")
        fi
        "$sdk/bin/cjc-frontend" --freestanding --target="$target" -O2 -Woff unused \
            "${sources[@]}" --import-path . --output-type=staticlib -o "$pkg.bc"
    done
    "$llvm/llvm-link" rt_*.bc -o all.bc
    "$llvm/opt" -passes='internalize,globaldce,default<O2>' \
        -internalize-public-api-list=cjKqueueTest,testErrno all.bc -o test.bc
    bash "$root/scripts/build_asm.sh" "$arch" "$arch" "$PWD/linux.o" -DLAYOUT=ON
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -Wno-override-module -O2 -c test.bc -o test.o
    runner=()
    if [[ $host != "$arch" ]]; then runner=("qemu-$arch"); fi
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -fuse-ld=lld -static \
        -Wl,--defsym=main=cjKqueueTest,--defsym=__error=testErrno test.o linux.o -o test
    "${runner[@]}" ./test || { rc=$?; echo "FAIL $target check $rc" >&2; exit "$rc"; }
    echo "PASS $target kevent ABI, dispatch, wakeup and signal context"
done
