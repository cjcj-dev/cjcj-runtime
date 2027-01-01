#!/usr/bin/env bash
# Compile the macOS address-wake functions to LLVM IR, then run them with Linux
# codegen and a recording __ulock_wake. Requires the SDK, a static Linux
# toolchain for each architecture and qemu-user for the non-host binary.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
llvm="$sdk/third_party/llvm/bin"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
host="$(uname -m)"
failed=0
for target in aarch64-apple-darwin x86_64-apple-darwin; do
    arch="${target%%-*}"
    mkdir "$build/$target"
    cd "$build/$target"
    for pkg in rt_asm rt_sys address_wait_test; do
        if [[ $pkg == address_wait_test ]]; then
            sources=("$root/packages/rt_sys/tests/darwin_address_wait_test.cj")
        else
            sources=("$root/packages/$pkg/src/"*.cj)
        fi
        "$sdk/bin/cjc-frontend" --freestanding --target="$target" -O2 -Woff unused \
            "${sources[@]}" --import-path . --output-type=staticlib -o "$pkg.bc"
    done
    "$llvm/llvm-link" ./*.bc -o all.bc 2>/dev/null
    "$llvm/opt" -passes='internalize,globaldce,default<O2>' \
        -internalize-public-api-list=cjAddressWakeTest all.bc -o test.bc
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -Wno-override-module -O2 -c test.bc -o test.o
    runner=()
    if [[ $host != "$arch" ]]; then runner=("qemu-$arch"); fi
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -fuse-ld=lld -static \
        -Wl,--defsym=main=cjAddressWakeTest test.o -o test
    rc=0
    "${runner[@]}" ./test || rc=$?
    if [[ $rc != 0 ]]; then
        echo "FAIL $target address wake check $rc" >&2
        failed=1
    else
        echo "PASS $target address wake retries EINTR"
    fi
done
exit "$failed"
