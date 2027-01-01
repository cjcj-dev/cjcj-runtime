#!/usr/bin/env bash
# Builds librt_zgc_cycle.a against the six lower packages in a temporary directory, runs
# the suite, audits the disassembly, and proves that two intentional breaks are caught.
set -euo pipefail

SDK_DIR="${CJCJ_SDK_DIR:-${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}}"
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(dirname "${PKG_DIR}")"
B="$(mktemp -d "${TMPDIR:-/tmp}/rt_zgc_cycle.XXXXXX")"
trap 'rm -rf "${B}"' EXIT

# A bootstrap SDK may need the newly built runtime to host the test executable.
runtime_dir="${CJCJ_TEST_RUNTIME_DIR:-${SDK_DIR}/runtime/lib/linux_x86_64_cjnative}"
export LD_LIBRARY_PATH="${runtime_dir}:${SDK_DIR}/runtime/lib/linux_x86_64_cjnative:${SDK_DIR}/third_party/llvm/lib:${SDK_DIR}/tools/lib:${LD_LIBRARY_PATH:-}"
CJC="${SDK_DIR}/bin/cjc"
OBJDUMP="${SDK_DIR}/third_party/llvm/bin/llvm-objdump"
[ -x "${OBJDUMP}" ] || OBJDUMP=objdump

lib() { # name, then sources
    local name="$1"; shift
    (cd "${B}" && "${CJC}" "$@" --import-path "${B}" --output-type=staticlib -o "${B}/lib${name}.a" -O2 -Woff all)
}

# build_engine <source dir> <output dir>: engine library plus test executable.
build_engine() {
    # Compiler-generated barriers must call the host GC. Hiding archive
    # symbols alone still binds calls inside the executable to the test GC.
    mkdir -p "$2/engine"
    local src
    for src in "$1"/*.cj; do
        sed 's/^package rt_zgc_cycle$/package test_zgc_cycle/' "$src" > "$2/engine/${src##*/}"
    done
    (cd "$2"
     "${CJC}" -p "$2/engine" --import-path "${B}" --output-type=staticlib -o "$2/librt_zgc_cycle.a" -O2 -Woff all
     "${CJC}" "${B}/rt_zgc_cycle_test.cj" -L "${runtime_dir}" --import-path "$2" --import-path "${B}" \
         "$2/librt_zgc_cycle.a" "${B}/librt_sched.a" "${B}/librt_zgc.a" "${B}/librt_obj.a" \
         "${B}/librt_mem.a" "${B}/librt_sys.a" "${B}/librt_asm.a" "${B}/rt_asm_x86_64.o" "${B}/cpu_gate_x86_64.o" \
         --link-option=--exclude-libs=librt_zgc_cycle.a:librt_zgc.a:librt_sys.a:librt_obj.a:librt_mem.a:librt_asm.a:librt_sched.a \
         -latomic -o "$2/rt_zgc_cycle_test" -O2 -Woff all)
}

echo "== dependencies"
asm_build="${ROOT}/../scripts/build_asm.sh"
for arch in x86_64; do
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "$arch" "${B}/rt_asm_$arch.o" -DLAYOUT=ON
    CANGJIE_HOME="${SDK_DIR}" bash "$asm_build" "$arch" "cpu_gate_$arch" "${B}/cpu_gate_$arch.o"
done
lib rt_asm -p "${ROOT}/rt_asm/src"
lib rt_sys -p "${ROOT}/rt_sys/src"
lib rt_mem -p "${ROOT}/rt_mem/src"
lib rt_obj "${ROOT}"/rt_obj/{object_header,stackmap,eh_lsda}.cj
lib rt_zgc "${ROOT}"/rt_zgc/src/z_*.cj
lib rt_sched -p "${ROOT}/rt_sched"

echo "== engine and suite"
sed 's/^import rt_zgc_cycle\./import test_zgc_cycle./' "${PKG_DIR}/tests/rt_zgc_cycle_test.cj" > "${B}/rt_zgc_cycle_test.cj"
build_engine "${PKG_DIR}/src" "${B}/green"
for t in pages pages-frag reloc-select live minor remset static-roots gc-headroom gc-large gc-tight pinned-retry remset-copy-clear mark-bytes mark-workers mark-cache partial-array parallel-weak root-workers exact-stackmap major inplace inplace-old big live-relocate live-pagealloc live-select live-control live-roots mcc-alloc mcc-barriers mcc-local mcc-gc-refs stress stress-tight; do
    timeout 120 "${B}/green/rt_zgc_cycle_test" "${t}"
done

echo "== audit"
[ -z "$(find "${PKG_DIR}" -name '*.c' -o -name '*.cpp')" ] || { echo "C sources found"; exit 1; }
python3 "${PKG_DIR}/tests/audit.py" source "${PKG_DIR}/src"
"${OBJDUMP}" -dr "${B}/green/librt_zgc_cycle.a" > "${B}/green.dis"
python3 "${PKG_DIR}/tests/audit.py" relocs "${B}/green.dis"
# Positive control: the same audit must reject code that allocates and checks overflow.
mkdir "${B}/probe"
cat > "${B}/probe/probe.cj" <<'PROBE'
package rt_zgc_cycle_probe
public class Box { public var v: Int64 = 0 }
public func leak(n: Int64): Box { let b = Box(); b.v = n + 1; return b }
PROBE
(cd "${B}/probe" && "${CJC}" -p "${B}/probe" --output-type=staticlib -o "${B}/probe/libprobe.a" -O2 -Woff all)
"${OBJDUMP}" -dr "${B}/probe/libprobe.a" > "${B}/probe.dis"
if python3 "${PKG_DIR}/tests/audit.py" relocs "${B}/probe.dis" > "${B}/probe.log"; then
    echo "audit accepted an allocating probe"; exit 1
fi
echo "  positive control rejected: $(grep -c FORBIDDEN "${B}/probe.log") forbidden targets in the probe"

# expect_red <name> <file> <line to delete> <test that must fail> <failure text> <test that must pass>
expect_red() {
    local dir="${B}/red-$1"
    mkdir -p "${dir}/src"
    cp "${PKG_DIR}"/src/*.cj "${dir}/src/"
    [ "$(grep -cxF -- "$3" "${dir}/src/$2")" = 1 ] || { echo "break '$1' does not apply"; exit 1; }
    grep -vxF -- "$3" "${PKG_DIR}/src/$2" > "${dir}/src/$2"
    build_engine "${dir}/src" "${dir}/out"
    timeout 60 "${dir}/out/rt_zgc_cycle_test" "$6"
    local rc=0
    timeout 60 "${dir}/out/rt_zgc_cycle_test" "$4" > "${dir}/log" || rc=$?
    cat "${dir}/log"
    [ "${rc}" = 1 ] && grep -qF -- "FAIL $5" "${dir}/log" || { echo "break '$1' was not caught as expected (rc=${rc})"; exit 1; }
    echo "  RED as expected: $1"
}
echo "== intentional breaks (on temporary copies)"
expect_red no-remset-scan z_driver.cj "    zRemsetScan(h)" \
    remset "old-to-young target survives on a live page" minor
expect_red no-forwarding-install z_relocate.cj \
    "        let _ = table.insert(zU64ToForwardingPtr(pos)) // forwarding-table install" \
    minor "object moved" pages
expect_red no-prologue-saves z_mutator.cj \
    "                    zVisitPrologueSaves(h, entry.prologue, caller, low, high, pair, stats)" \
    exact-stackmap "prologue callee-saved root survived" minor
expect_red no-live-select z_relocate.cj \
    "            bytes = bytes + zRunSelectGroup(h, young, selBuf, Z_SELECT_CANDIDATE_SMALL, nSmall, usableSmall, keep)" \
    reloc-select "sparse young page objects were evacuated" pages-frag

echo "ALL rt_zgc_cycle TESTS PASSED"
