#!/usr/bin/env bash
# Compile Apple rt_net branches to LLVM IR, then execute the real Darwin socket PAL
# with Linux codegen and a recording libSystem boundary across all 5 Apple targets.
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
    for pkg in rt_asm rt_sys rt_mem rt_sched rt_sync rt_net; do
        sources=("$root/packages/$pkg/src/"*.cj)
        if [[ $pkg == rt_sched ]]; then
            sources=("$root/packages/rt_sched/"*.cj)
        elif [[ $pkg == rt_net ]]; then
            sources=("$root/packages/rt_net/src/"*.cj "$root/packages/rt_net/tests/darwin_net_pal_test.cj")
        fi
        "$sdk/bin/cjc-frontend" --freestanding --target="$target" -O2 -Woff unused \
            "${sources[@]}" --import-path . --output-type=staticlib -o "$pkg.bc"
    done
    "$llvm/llvm-link" rt_*.bc -o all.bc
    "$llvm/opt" -passes='internalize,globaldce,default<O2>' \
        -internalize-public-api-list=cjDarwinNetPalTest,testErrno,testThreadId,testClose,testFcntl,testSocket,testBind,testListen,testAccept,testConnect,testSend,testSendto,testRecv,testRecvfrom,testSendmsg,testShutdown,testSetsockopt,testGetsockopt,testGetsockname,testGetpeername,testPoll \
        all.bc -o test.bc
    bash "$root/scripts/build_asm.sh" "$arch" "$arch" "$PWD/linux.o" -DLAYOUT=ON
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -Wno-override-module -O2 -c test.bc -o test.o
    runner=()
    if [[ $host != "$arch" ]]; then runner=("qemu-$arch"); fi
    "$llvm/clang" --target="$arch-unknown-linux-gnu" -fuse-ld=lld -static \
        -Wl,--defsym=main=cjDarwinNetPalTest \
        -Wl,--defsym=__error=testErrno \
        -Wl,--defsym=pthread_threadid_np=testThreadId \
        -Wl,--defsym=close=testClose \
        -Wl,--defsym=cj_darwin_fcntl=testFcntl \
        -Wl,--defsym=socket=testSocket \
        -Wl,--defsym=bind=testBind \
        -Wl,--defsym=listen=testListen \
        -Wl,--defsym=accept=testAccept \
        -Wl,--defsym=connect=testConnect \
        -Wl,--defsym=send=testSend \
        -Wl,--defsym=sendto=testSendto \
        -Wl,--defsym=recv=testRecv \
        -Wl,--defsym=recvfrom=testRecvfrom \
        -Wl,--defsym=sendmsg=testSendmsg \
        -Wl,--defsym=shutdown=testShutdown \
        -Wl,--defsym=setsockopt=testSetsockopt \
        -Wl,--defsym=getsockopt=testGetsockopt \
        -Wl,--defsym=getsockname=testGetsockname \
        -Wl,--defsym=getpeername=testGetpeername \
        -Wl,--defsym=poll=testPoll \
        test.o linux.o -o test
    "${runner[@]}" ./test || { rc=$?; echo "FAIL $target check $rc" >&2; exit "$rc"; }
    echo "PASS $target Darwin socket PAL (fcntl/SO_NOSIGPIPE/sendmsg/poll/errno/sockaddr)"
done
