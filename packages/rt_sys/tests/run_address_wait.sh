#!/usr/bin/env bash
# Compile the macOS, iOS and Windows address waits to LLVM IR, then run them with Linux
# codegen against recording system functions. Requires the SDK, a static Linux
# toolchain for each architecture and qemu-user for the non-host binary.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
llvm="$sdk/third_party/llvm/bin"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
host="$(uname -m)"
failed=0
for row in aarch64-apple-darwin:macos x86_64-apple-darwin:macos aarch64-apple-ios:ios \
    x86_64-w64-mingw32:windows; do
    target="${row%%:*}"
    platform="${row#*:}"
    arch="${target%%-*}"
    mkdir "$build/$target"
    cd "$build/$target"
    for pkg in rt_asm rt_sys address_wait_test; do
        if [[ $pkg == address_wait_test ]]; then
            sources=("$root/packages/rt_sys/tests/${platform}_address_wait_test.cj")
        else
            sources=("$root/packages/$pkg/src/"*.cj)
        fi
        "$sdk/bin/cjc-frontend" --freestanding --target="$target" -O2 -Woff unused \
            "${sources[@]}" --import-path . --output-type=staticlib -o "$pkg.bc"
    done
    "$llvm/llvm-link" ./*.bc -o all.bc 2>/dev/null
    "$llvm/opt" -passes='internalize,globaldce,default<O2>' \
        -internalize-public-api-list=cjAddressWaitTest all.bc -o test.bc
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -Wno-override-module -O2 -c test.bc -o test.o
    runner=()
    if [[ $host != "$arch" ]]; then runner=("qemu-$arch"); fi
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -fuse-ld=lld -static \
        -Wl,--defsym=main=cjAddressWaitTest test.o -o test
    rc=0
    "${runner[@]}" ./test || rc=$?
    if [[ $rc != 0 ]]; then
        echo "FAIL $target address wait check $rc" >&2
        failed=1
    else
        echo "PASS $target address wait"
    fi
done
exit "$failed"
