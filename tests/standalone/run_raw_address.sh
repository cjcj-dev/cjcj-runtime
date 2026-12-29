#!/usr/bin/env bash
# Pass the Linux x86-64 install prefix produced by verify_all.sh.
set -euo pipefail
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
prefix="${1:?Pass the runtime install prefix}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
"$sdk/bin/cjc" --freestanding -O2 --import-path "$prefix/modules/linux_x86_64_cjnative" \
    --output-type=staticlib "$(dirname "$0")/fixtures/raw_address.cj" -o "$work/libtest.a"
"$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main=rawAddressMain,--gc-sections \
    "$work/libtest.a" "$prefix/lib/linux_x86_64_cjnative/libcangjie-runtime.a" -o "$work/test"
"$work/test"
echo "PASS 80 outstanding raw addresses and 10000 reuse cycles"
