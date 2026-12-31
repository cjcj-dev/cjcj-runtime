#!/usr/bin/env bash
# Build individual Linux assembly objects for the package-level test harnesses.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CANGJIE_HOME="${CJCJ_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME or CJCJ_SDK_DIR}}"
arch="$1"
src="$2"
out="$3"
shift 3
if [[ "$src" != *.cj ]]; then
    src="$root/packages/rt_asm/src/asm/$src.cj"
fi
if [[ "${src##*/}" == "$arch.cj" ]]; then
    set -- -DPACKAGE_IR=ON "$@"
fi
cmake -DARCH="$arch" -DOS=linux -DTRIPLE="$arch-unknown-linux-gnu" \
    -DSOURCE="$src" -DOUTPUT="$out" -DFLAGS=-fPIC "$@" -P "$root/cmake/GlobalAsm.cmake"
