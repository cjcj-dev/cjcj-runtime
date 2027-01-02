#!/usr/bin/env bash
# Build the Linux x86-64 loader tests in isolation from the host runtime.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
sdk="${CJCJ_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME to the SDK under test}}"
export CANGJIE_HOME="$sdk"
export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_x86_64_cjnative:$sdk/lib/linux_x86_64_cjnative:$sdk/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
build="$(mktemp -d "${TMPDIR:-/tmp}/rt_loader.XXXXXX")"
trap 'rm -rf "$build"' EXIT
cd "$build"

for obj in x86_64 cpu_gate_x86_64; do
    bash "$root/scripts/build_asm.sh" x86_64 "$obj" "$build/$obj.o" -DLAYOUT=ON
done
# The hosted driver needs hosted import metadata and assembly entry points.
# Registration runs before managed startup, so the loader and its memory and
# syscall paths must use the freestanding ABI, just as in the runtime.
mkdir native
native=(--freestanding --target=x86_64-unknown-linux-gnu --import-path native --output-type=staticlib -O2)
for pkg in rt_asm rt_sys rt_mem; do
    "$sdk/bin/cjc" -p "$root/packages/$pkg/src" --import-path . --output-type=staticlib -O2 -o "lib$pkg.a"
    "$sdk/bin/cjc" "${native[@]}" -p "$root/packages/$pkg/src" -o "native/lib$pkg.a"
done
"$sdk/bin/cjc" "${native[@]}" "$root"/packages/rt_loader/src/*.cj "$root/packages/rt_loader/tests/cache_probe.cj" \
    -o librt_loader.a
"$sdk/bin/cjc" -O2 "$root/packages/rt_loader/tests/rt_loader_test.cj" --import-path . \
    librt_loader.a native/librt_mem.a native/librt_sys.a librt_asm.a \
    x86_64.o cpu_gate_x86_64.o --link-option=--exclude-libs=ALL -latomic -o rt_loader_test
timeout 90 ./rt_loader_test
