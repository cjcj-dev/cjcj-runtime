#!/usr/bin/env bash
# Run build.cj outside cjpm. Tests use this to build other targets and single
# assembly units: inputs are environment variables (see ENV_INPUTS in build.cj),
# `global-asm KEY=VALUE...` lowers one source.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME}"
case "$(uname -s)-$(uname -m)" in
    Linux-*) export LD_LIBRARY_PATH="$sdk/runtime/lib/linux_$(uname -m)_cjnative:$sdk/lib/linux_$(uname -m)_cjnative:$sdk/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;;
    Darwin-*) export DYLD_LIBRARY_PATH="$sdk/runtime/lib/darwin_$(uname -m)_cjnative:$sdk/lib/darwin_$(uname -m)_cjnative:$sdk/tools/lib:$sdk/third_party/llvm/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" ;;
esac

key="$({ cat "$root/build.cj"; echo "$sdk"; ls -lL "$sdk/bin/cjc"; } | cksum | cut -d' ' -f1)"
bin="$root/target/build-script/$key/build-script"
if [[ ! -x "$bin" ]]; then
    mkdir -p "$(dirname "$bin")"
    tmp="$(mktemp -d "$(dirname "$bin")/tmp.XXXXXX")"
    (cd "$tmp" && "$sdk/bin/cjc" "$root/build.cj" -o build-script >&2)
    # Concurrent callers race to the same name with equivalent binaries.
    mv -f "$tmp/build-script" "$bin"
    rm -rf "$tmp"
fi
# Directives on stdout are for cjpm. Failures are repeated on stderr.
CJPM_MANIFEST_DIR="$root" exec "$bin" "$@" >/dev/null
