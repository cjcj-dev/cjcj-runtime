#!/usr/bin/env bash
# Compile the Darwin virtual memory PAL to LLVM IR for macOS arm64, macOS x64
# and iOS arm64, then run it with Linux codegen against recording VM functions.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
llvm="$sdk/third_party/llvm/bin"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
host="$(uname -m)"
failed=0
for target in aarch64-apple-darwin x86_64-apple-darwin aarch64-apple-ios; do
    arch="${target%%-*}"
    mkdir "$build/$target"
    cd "$build/$target"
    for pkg in rt_asm rt_sys darwin_vmem_test; do
        if [[ $pkg == darwin_vmem_test ]]; then
            sources=("$root/packages/rt_sys/tests/darwin_vmem_test.cj")
        else
            sources=("$root/packages/$pkg/src/"*.cj)
        fi
        "$sdk/bin/cjc-frontend" --freestanding --target="$target" -O2 -Woff unused \
            "${sources[@]}" --import-path . --output-type=staticlib -o "$pkg.bc"
    done
    "$llvm/llvm-link" ./*.bc -o all.bc 2>/dev/null
    "$llvm/opt" -passes='internalize,globaldce,default<O2>' \
        -internalize-public-api-list=cjDarwinVmemTest all.bc -o test.bc
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -Wno-override-module -O2 -c test.bc -o test.o
    runner=()
    if [[ $host != "$arch" ]]; then runner=("qemu-$arch"); fi
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -fuse-ld=lld -static \
        -Wl,--defsym=main=cjDarwinVmemTest test.o -o test
    rc=0
    "${runner[@]}" ./test || rc=$?
    if [[ $rc != 0 ]]; then
        echo "FAIL $target darwin vmem check $rc" >&2
        failed=1
    else
        echo "PASS $target darwin vmem"
    fi
done
exit "$failed"
