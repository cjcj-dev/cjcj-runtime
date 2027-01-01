#!/usr/bin/env bash
# Inspect the Windows implementation, even on a Linux build host. A rejected
# registration must return zero without allocating or associating the handle.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
prefix="${1:+$(cd "$1" && pwd)}"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
cd "$build"
for pkg in rt_asm rt_sys rt_mem rt_sched; do
    dir="$root/packages/$pkg/src"
    if [[ $pkg == rt_sched ]]; then dir="$root/packages/$pkg"; fi
    "$sdk/bin/cjc-frontend" --freestanding --target=x86_64-w64-mingw32 -O2 -Woff unused \
        "$dir"/*.cj --import-path . --output-type=staticlib -o "$pkg.bc"
done
"$sdk/third_party/llvm/bin/opt" -O2 -S rt_sched.bc -o - |
    sed -n '/^define .*schedLiveSchdpollNotifyAdd/,/^}/p' > notify.ll
if ! grep -Eq '^[[:space:]]+ret i64 0(,|$)' notify.ll ||
    grep -Eq ' (call|invoke|store|atomicrmw|cmpxchg) ' notify.ll; then
    echo "FAIL Windows NotifyAdd must reject unsupported callbacks without side effects" >&2
    exit 1
fi
echo "PASS Windows NotifyAdd"

# With a linked Windows installation, also exercise the DLL initializer table.
[[ -n $prefix ]] || exit 0
lib="$prefix/lib/windows_x86_64_cjnative"
shared="$prefix/runtime/lib/windows_x86_64_cjnative"
cp "$shared/libcangjie-runtime.dll" .
cc=("${CLANG:-$sdk/third_party/llvm/bin/clang}" --target=x86_64-w64-mingw32 -fuse-ld=lld)
"${cc[@]}" -shared -Wl,-e,__CJ_DllMainCRTStartupV1 "$root/tests/soundness/dll_initializer.c" \
    "$lib/cjstart.o" "$lib/cjstartdllentry.o" "$shared/libcangjie-runtime.dll.a" -o fixture.dll
"${cc[@]}" -I"$prefix/runtime/include" "$root/tests/soundness/dll_loader.c" \
    "$shared/libcangjie-runtime.dll.a" -o host.exe
timeout 30 "${WINE:-wine}" host.exe
