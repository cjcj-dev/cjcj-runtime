#!/usr/bin/env bash
# Run package-private checks against the normal freestanding Linux LTO build.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
sdk="${CANGJIE_HOME:?Set CANGJIE_HOME to the compiler SDK}"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
mkdir "$build/src"
cp -R "$root"/{build.cj,cjpm.toml,include,packages,scripts,src} "$build/src/"
cp "$root/tests/soundness/atomics_and_hooks.cj" "$build/src/packages/rt_asm/src/"
cp "$root/tests/soundness/scheduler.cj" "$build/src/packages/rt_sched/"
cp "$root/tests/soundness/checks.cj" "$build/src/packages/rt_api/src/"
cp "$root/tests/soundness/lifecycle.cj" "$build/src/packages/rt_api/src/"
cp "$root/tests/soundness/future_broadcast.cj" "$build/src/packages/rt_api/src/"
cp "$root/tests/soundness/close.cj" "$build/src/packages/rt_net/src/"
cp "$root/tests/soundness/demangle_checks.cj" "$build/src/packages/rt_eh/src/"
cp "$root/tests/soundness/spinner.cj" "$build/src/packages/rt_sync/src/"
cp "$root/tests/soundness/zgc_checks.cj" "$build/src/packages/rt_zgc_cycle/src/"
cp "$root/tests/soundness/loader_checks.cj" "$build/src/packages/rt_loader/src/"
python3 "$root/tests/soundness/layout.py" "$build/src/packages"
python3 "$root/tests/soundness/static_guards.py" --root "$root" --no-siblings
# All platform N2CStub implementations must pin via MRT_SetNativeStackPin,
# never MRT_SetStackGrow (which disables stable-stack growth inside @C callbacks).
python3 - "$root/packages/rt_asm/src/asm" <<'PY'
from pathlib import Path
import re, sys

asm_dir = Path(sys.argv[1])
n2c_targets = 0
for p in sorted(asm_dir.glob("*.cj")):
    text = p.read_text()
    if "MRT_SetStackGrow" in text:
        sys.exit(f"FAIL n2cStackPinGuard: forbidden MRT_SetStackGrow reference in {p.name}")
    if "CJ_MCC_N2CStub" in text:
        pins = len(re.findall(r"\b_?MRT_SetNativeStackPin\b", text))
        shared_map = {
            "rt_stubs_aarch64.cj": ("aarch64 ELF", "aarch64 Mach-O"),
            "rt_stubs_x86_64.cj": ("x86_64 ELF", "x86_64 Mach-O"),
        }
        targets = shared_map.get(p.name, (p.name,))
        n2c_targets += len(targets)
        if len(targets) == 2:
            # Both object formats share this file. Pin calls must stay in shared
            # code, outside every .ifdef/.ifndef .Ldarwin arm.
            pins, gates = 0, []
            for line in text.splitlines():
                word = line.split("//")[0].split()
                if word and word[0].startswith(".if"):
                    gates.append(".Ldarwin" in word or "darwin" in line)
                elif word and word[0] == ".endif":
                    gates.pop()
                elif not any(gates) and re.search(r"\bMRT_SetNativeStackPin\b", line.split("//")[0]):
                    pins += 1
        if pins < 2:
            sys.exit(f"FAIL n2cStackPinGuard: {p.name} has {pins} MRT_SetNativeStackPin calls (need >= 2)")
if n2c_targets < 5:
    sys.exit(f"FAIL n2cStackPinGuard: expected >= 5 N2CStub asm targets, found {n2c_targets}")
print(f"PASS n2cStackPinGuard ({n2c_targets} asm targets)")
PY
# Under `cjc --freestanding`, package init functions are pruned; non-literal top-level
# `var` initializers (const refs, shifts, expressions, calls) are silently zeroed into `.bss`.
python3 - "$root/packages" <<'PY'
from pathlib import Path
import re, sys

pkg_root = Path(sys.argv[1])
lit_re = re.compile(r"^(?:(?:0[xX][0-9a-fA-F_]+|[0-9][0-9_]*)(?:[ui](?:8|16|32|64))?|true|false)$")
zero_ctor_re = re.compile(
    r"^(?:CPointer<[^>]+>\(\)"
    r"|VArray<[^,]+,\s*\$\d+>\(repeat:\s*0(?:[ui](?:8|16|32|64))?\)"
    r"|[A-Z][A-Za-z0-9_]*\((?:CPointer<[^>]+>\(\))?\))$"
)
var_re = re.compile(
    r"^(?:(?:public|internal|private|protected)\s+)?var\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*[^=]+)?\s*=\s*(.+)$"
)
checked = 0
bad = []
for p in sorted(pkg_root.rglob("*.cj")):
    rel = p.relative_to(pkg_root)
    if rel.parts[0] == "rt_wasm" or "tests" in rel.parts:
        continue
    depth = 0
    in_block = False
    for lineno, line in enumerate(p.read_text().splitlines(), 1):
        i = 0
        chars = []
        start_depth = depth
        while i < len(line):
            if in_block:
                if line[i:i + 2] == "*/":
                    in_block = False
                    i += 2
                else:
                    i += 1
            elif line[i:i + 2] == "/*":
                in_block = True
                i += 2
            elif line[i:i + 2] == "//":
                break
            elif line[i] == '"':
                chars.append('"')
                i += 1
                while i < len(line):
                    if line[i] == "\\" and i + 1 < len(line):
                        i += 2
                    elif line[i] == '"':
                        chars.append('"')
                        i += 1
                        break
                    else:
                        i += 1
            else:
                ch = line[i]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                chars.append(ch)
                i += 1
        code = "".join(chars).strip()
        if start_depth != 0:
            continue
        m = var_re.match(code)
        if not m:
            continue
        checked += 1
        name, rhs = m.group(1), m.group(2).strip()
        if not (lit_re.match(rhs) or zero_ctor_re.match(rhs)):
            bad.append(f"{rel}:{lineno}: {name} = {rhs}")
if checked < 50:
    sys.exit(f"FAIL freestandingGlobalsGuard(source): expected >= 50 top-level vars, scanned {checked}")
if bad:
    sys.exit("FAIL freestandingGlobalsGuard(source): non-literal top-level var initializer(s):\n  " + "\n  ".join(bad))
print(f"PASS freestandingGlobalsGuard(source) ({checked} top-level vars)")
PY
# Verify compiled librt_sched.a places critical non-zero globals in data (D/d, not B/b/S/s)
# with exact initial byte values across linux-x64, darwin-arm64, and darwin-x64.
fg_pids=()
for fg_plat in linux-x64 darwin-arm64 darwin-x64; do
    (
        CANGJIE_HOME="$sdk" OUT_DIR="$build/fg_$fg_plat" CJCJ_TARGET_PLATFORM="$fg_plat" CJCJ_COMPILE_ONLY=ON \
            bash "$root/scripts/build_script.sh"
    ) &
    fg_pids+=("$!")
done
for fg_pid in "${fg_pids[@]}"; do
    wait "$fg_pid"
done
python3 - "$sdk/third_party/llvm/bin" "$build" <<'PY'
from pathlib import Path
import re, struct, subprocess, sys

llvm_bin = Path(sys.argv[1])
build = Path(sys.argv[2])
llvm_nm = str(llvm_bin / "llvm-nm")
llvm_ar = str(llvm_bin / "llvm-ar")
llvm_objdump = str(llvm_bin / "llvm-objdump")

targets = [
    ("linux-x64", {"g_pageSize": 4096, "g_cjthreadStackReservedState": 8192, "g_stoppedCursor": 64}),
    ("darwin-arm64", {"g_pageSize": 16384, "g_cjthreadStackReservedState": 8192, "g_stoppedCursor": 64}),
    ("darwin-x64", {"g_pageSize": 4096, "g_cjthreadStackReservedState": 8192, "g_stoppedCursor": 64}),
]
mangled = {
    "g_pageSize": "CN8rt_sched10g_pageSizeE",
    "g_cjthreadStackReservedState": "CN8rt_sched28g_cjthreadStackReservedStateE",
    "g_stoppedCursor": "CN8rt_sched15g_stoppedCursorE",
}

def read_section_bytes(obj: Path, sec_name: str) -> dict[int, int]:
    sec_query = sec_name.split(",")[-1]
    out = subprocess.check_output([llvm_objdump, "-s", "-j", sec_query, str(obj)], text=True)
    data = {}
    in_sec = False
    for line in out.splitlines():
        if line.startswith("Contents of section "):
            in_sec = line.endswith(f"{sec_query}:")
            continue
        if not in_sec:
            continue
        m = re.match(r"^\s+([0-9a-fA-F]+)\s+(.*)$", line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        hex_field = m.group(2)[:35]
        hex_str = "".join(hex_field.split())
        raw = bytes.fromhex(hex_str)
        for i, b in enumerate(raw):
            data[addr + i] = b
    return data

errors = []
for plat, expected_vals in targets:
    archive = build / f"fg_{plat}" / "target" / "librt_sched.a"
    if not archive.is_file():
        sys.exit(f"FAIL freestandingGlobalsGuard: missing {archive}")
    nm_out = subprocess.check_output([llvm_nm, "--defined-only", str(archive)], text=True)
    prefix = "__" if plat.startswith("darwin-") else "_"
    for name, expected in expected_vals.items():
        sym = prefix + mangled[name]
        matches = []
        for line in nm_out.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[2] == sym:
                matches.append(parts[1])
        if len(matches) != 1:
            errors.append(f"{plat} {name} ({sym}): expected 1 definition in llvm-nm, found {matches}")
            continue
        sym_type = matches[0]
        if sym_type not in ("D", "d"):
            errors.append(f"{plat} {name} ({sym}): section type '{sym_type}' (must be D/d data, not bss/common)")
            continue
    extract_dir = build / f"fg_x_{plat}"
    extract_dir.mkdir(exist_ok=True)
    subprocess.check_call([llvm_ar, "x", str(archive)], cwd=str(extract_dir))
    found_vals = {}
    for obj in sorted(extract_dir.glob("*.o")):
        syms_out = subprocess.check_output([llvm_objdump, "--syms", str(obj)], text=True)
        for line in syms_out.splitlines():
            parts = line.split()
            if len(parts) < 5:
                continue
            sym_name = parts[-1]
            for name, expected in expected_vals.items():
                if sym_name == prefix + mangled[name] and "O" in parts[1:-1]:
                    sym_addr = int(parts[0], 16)
                    sec_name = parts[parts.index("O") + 1]
                    sec_bytes = read_section_bytes(obj, sec_name)
                    if all((sym_addr + i) in sec_bytes for i in range(8)):
                        raw8 = bytes(sec_bytes[sym_addr + i] for i in range(8))
                        found_vals[name] = struct.unpack("<Q", raw8)[0]
    for name, expected in expected_vals.items():
        if name not in found_vals:
            if not any(f"{plat} {name} " in e for e in errors):
                errors.append(f"{plat} {name}: could not extract 8-byte initial value from {archive}")
        elif found_vals[name] != expected:
            errors.append(f"{plat} {name}: initial value {found_vals[name]} != expected {expected}")
if errors:
    sys.exit("FAIL freestandingGlobalsGuard(binary):\n  " + "\n  ".join(errors))
print("PASS freestandingGlobalsGuard (linux-x64, darwin-arm64, darwin-x64)")
PY
# Verify build.cj and build_script.sh never leak SDK third_party/llvm/lib or
# SDK loader paths into external cross-toolchains that link libLLVM via RUNPATH.
llvm_soname="$(readelf -d "$sdk/third_party/llvm/lib/libLLVM.so" | sed -nE 's/.*\(SONAME\).*\[([^]]+)\].*/\1/p')"
if [[ -z "$llvm_soname" ]]; then
    echo "FAIL externalToolchainLoaderIsolation: missing SONAME on $sdk/third_party/llvm/lib/libLLVM.so" >&2
    exit 1
fi
ext_tc="$build/ext_toolchain"
mkdir -p "$ext_tc/bin" "$ext_tc/lib" "$ext_tc/custom_lib" "$ext_tc/out"
cat > "$ext_tc/llvm_stub.c" <<'EOF'
int cjcjExternalLlvmProbe(void) { return 42; }
EOF
cat > "$ext_tc/cross_clang.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern int cjcjExternalLlvmProbe(void);
int main(int argc, char **argv) {
    if (cjcjExternalLlvmProbe() != 42) return 99;
    const char *ldp = getenv("LD_LIBRARY_PATH");
    const char *expect = getenv("EXPECT_EXT_LD_LIBRARY_PATH");
    if (expect) {
        if (!ldp || strcmp(ldp, expect) != 0) {
            fprintf(stderr, "unexpected LD_LIBRARY_PATH: got '%s', want '%s'\n", ldp ? ldp : "<unset>", expect);
            return 96;
        }
    } else if (ldp != NULL) {
        fprintf(stderr, "unexpected LD_LIBRARY_PATH: got '%s', want <unset>\n", ldp);
        return 95;
    }
    const char *real = getenv("REAL_EXT_CLANG");
    if (!real) return 98;
    argv[0] = (char *)real;
    execv(real, argv);
    perror("execv");
    return 97;
}
EOF
"$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -shared -fPIC "-Wl,-soname,$llvm_soname" \
    "$ext_tc/llvm_stub.c" -o "$ext_tc/lib/$llvm_soname"
"$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--enable-new-dtags -Wl,-rpath,'$ORIGIN/../lib' \
    -L"$ext_tc/lib" "$ext_tc/cross_clang.c" "-l:$llvm_soname" -o "$ext_tc/bin/cross-clang"
# Positive control: SDK third_party/llvm/lib in LD_LIBRARY_PATH must override RUNPATH and fail with 127.
set +e
LD_LIBRARY_PATH="$sdk/third_party/llvm/lib" REAL_EXT_CLANG="$sdk/third_party/llvm/bin/clang" \
    "$ext_tc/bin/cross-clang" --version >/dev/null 2>&1
ext_ctrl_rc=$?
set -e
if [[ "$ext_ctrl_rc" -ne 127 ]]; then
    echo "FAIL externalToolchainLoaderIsolation: positive control exited $ext_ctrl_rc (want 127)" >&2
    exit 1
fi
env -u LD_LIBRARY_PATH CANGJIE_HOME="$sdk" REAL_EXT_CLANG="$sdk/third_party/llvm/bin/clang" \
    bash "$build/src/scripts/build_script.sh" global-asm \
    ARCH=x86_64 OS=windows TRIPLE=x86_64-w64-mingw32 \
    SOURCE="$build/src/packages/rt_asm/src/asm/cjstart_x86_64_win.cj" \
    OUTPUT="$ext_tc/out/clean.o" CLANG="$ext_tc/bin/cross-clang"
test -s "$ext_tc/out/clean.o"
env -u LD_LIBRARY_PATH \
    LD_LIBRARY_PATH="$sdk/third_party/llvm/lib:$ext_tc/custom_lib:$sdk/runtime/lib/linux_x86_64_cjnative" \
    CANGJIE_HOME="$sdk" REAL_EXT_CLANG="$sdk/third_party/llvm/bin/clang" \
    EXPECT_EXT_LD_LIBRARY_PATH="$ext_tc/custom_lib" \
    bash "$build/src/scripts/build_script.sh" global-asm \
    ARCH=x86_64 OS=windows TRIPLE=x86_64-w64-mingw32 \
    SOURCE="$build/src/packages/rt_asm/src/asm/cjstart_x86_64_win.cj" \
    OUTPUT="$ext_tc/out/filtered.o" CLANG="$ext_tc/bin/cross-clang"
test -s "$ext_tc/out/filtered.o"
echo "PASS externalToolchainLoaderIsolation ($llvm_soname)"
CANGJIE_HOME="$sdk" OUT_DIR="$build/out" CJCJ_TARGET_PLATFORM=linux-x64 \
    CJCJ_LINK_OPTIONS="-Wl,--wrap=calloc,--wrap=free" bash "$build/src/scripts/build_script.sh"
"$sdk/third_party/llvm/bin/llvm-dis" "$build/out/target/runtime.prelink.bc" -o - |
    python3 "$root/tests/soundness/aliases.py"
python3 "$root/tests/soundness/symbol_hygiene.py" --root "$root" --out "$build/out" \
    --nm "$sdk/third_party/llvm/bin/llvm-nm"
# Give each case a fresh process and a fresh scheduler.
# The cases are internal symbols, so link the object that still has them global.
failed=0
for name in heapLayout threadLayout schedulerLayout atomicsAndHooks \
    schedulerStorage retireProbe twoSearchers remoteRetry deadlineReset expiredDeadline \
    burstBoundary burstRollback batchFairness globalSplice freeSplice recvWindow zeroTimeoutReady spinnerWake \
    streamTransferDeadline datagramTransferDeadline \
    threadStateAbi shutdownRace closeRace rawAddressBoundsAndReuse workerCap idleHandoff \
    boundCarriers detachedCompletion lostWakeup batchWakeLimit callbackReap \
    handleRecycle readRefRanges stripeFlush stripeRollover carrierPermits schedulerClock \
    dedupLockOrder shutdownPendingFutex sretRootRange fastMapCapacityOverflow outerExtSlotReuse \
    nameCatalogOrder interfaceListGrowth \
    ehTableZgcRoot lsdaCleanupAndEncoding stackGuardPreemptPreserve \
    sockBufDoubleClose osAddrWaitTimeout semMultiPermit \
    futureBroadcastNative futureBroadcastNativeActive futureBroadcastManaged futureBroadcastMixed \
    multiDsoPendingInit timBuildOwnerLogicalTid qualNameNoArenaLeak \
    stackGuardDeepRearm loaderSubPkgNoArenaLeak poisonPreservesCarrierContext \
    rtApplyOffHeapRootNode enumCtorConcurrentParse timGenericDescGrowth \
    buildPkgSnapshotOver64 timOuterTiRawArray recursiveOptionEnumKind \
    ehDemangleStackTraceFix pkgInitPurgeRevalidate \
    pkgInitCoordinatorRace pendingSignalRace failedLayoutPublication layoutRangeErrors \
    localRegionDeepNesting globalMarkWithoutMutator fallbackTlsZgcRoot \
    waitqueueParkNoCjthread signalHandlerCapError signalActionRejected \
    localRegionFormalFixes loaderFormalDlopenUnloadFixes \
    zgcPromotedRemsetEpochAlias zgcHeapDumpAllocLock zgcPageAllocAndTlabBounds \
    zgcPreloadedStaleNullSelfHeal zgcWeakLoadBarrierMarkGoodHeal zgcMakeLoadGoodAarch64Routing \
    syncStarvingHandoffNoSteal syncMutexMonitorAndSaferegionGuards timerPeriodicStopAndResetMoving \
    standalonePreemptAndGuardConstruct ehWalkMonotoneAndGuardConstruct \
    slabDestroyFullPages spawnTaskOverflowNoDrop shutdownDrainsMnWorkers \
    binaryParserBoundsAndOverflow stackMapBoundsAndOverflow safepointRflagsAndLifecycleGuards \
    widthControllerAndDisarm iouringUserDataAndDrain \
    syncLockdepCycleCheck iouringBatchedSubmitAndDrain iouringPerPShardsAndFixedBufs \
    enumKind2TagUnsigned zgcArrayCopyStructBarriers zgcArrayCopyGenericDispatch zgcCopySmallFastOverlap \
    zgcArrayCopyBatchAndRemset zgcMarkStackReuseAndRingCount zgcArrayCopyUnalignedAndFallbackBounds \
    demanglePrefixNestedAndTimeoutSaturation cmdArgsRetainRetiredBuffers netSockStrToNetTypeNulBounds \
    loaderIsTupleTypeOfNullGuards zgcDynamicTenuringNoOverflow \
    schedConfigKeysAndDecimalOverflow prettyOrderPrefixBufferBounds darwinBroadcastSocketOption \
    demangleFileNumberAfterCount demangleArktsPackage \
    loaderSymbolNameAllocFailure loaderPendingInitUnloadSafety prettyU64ExhaustedScratch parsePosNumberRejectsZero \
    schedStartCasBeforeMonitor zgcLocalWriteGenericFullSize darwinUnixPathTruncationCheck \
    lockdepAddressReuseTracking lockdepMovedMutexTracking lockdepRetireCleanup \
    iouringAcceptRearm iouringDrainSingleRecycle \
    exclusiveCreateFailure fdManagerCreateFailure recursiveLockCreate hostPageSize pageSizeBounds \
    schedNativeTlsFastPathAndOverride \
    libraryNameAllocFailure futureNodeAllocFailure \
    monitorNodeAllocFailure hookNodeAllocFailure taskLocalPublishFailureRecycle; do
    "$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main="$name" \
        -Wl,--wrap=calloc,--wrap=free "$build/out/target/runtime.localized.o" -lpthread -ldl -o "$build/checks"
    if timeout 10 "$build/checks"; then
        echo "PASS $name"
    else
        rc=$?
        echo "FAIL $name ($rc)"
        # Do not run the runtime with a known corrupt layout.
        if [[ "$name" == heapLayout || "$name" == threadLayout || "$name" == schedulerLayout ]]; then
            grep -F "return ${rc}i32" "$build/src/packages/rt_zgc_cycle/src/layout.cj" \
                "$build/src/packages/rt_zgc_cycle/src/z_roots_live.cj" || true
            exit 1
        fi
        failed=1
    fi
done
# Negative control: CJCJ_RT_LOCKDEP=strict must trap on AB-BA lock-order inversion.
"$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wl,--defsym=main=syncLockdepStrictTrap \
    -Wl,--wrap=calloc,--wrap=free "$build/out/target/runtime.localized.o" -lpthread -ldl -o "$build/checks"
set +e
timeout 10 "$build/checks" >/dev/null 2>&1
strict_rc=$?
set -e
if [[ "$strict_rc" -gt 128 ]]; then
    echo "PASS syncLockdepStrictTrap (trapped rc=$strict_rc)"
else
    echo "FAIL syncLockdepStrictTrap (expected trap >128, got $strict_rc)"
    failed=1
fi
# Live managed test: @C callback (CJ_MCC_N2CStub) growing >32 KiB on a 16 KiB M:N stack.
"$sdk/bin/cjc" "$root/tests/soundness/n2c_stack_grow.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/n2c_stack_grow"
if CJCJ_COSTACK_KB=16 LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 10 "$build/n2c_stack_grow"; then
    echo "PASS n2cStackGrow"
else
    rc=$?
    echo "FAIL n2cStackGrow ($rc)"
    failed=1
fi
# Live managed test: >10 ref args surviving prologue CJ_MCC_StackGrowStub under GC stress.
"$sdk/bin/cjc" "$root/tests/soundness/stack_slot_args.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/stack_slot_args"
if CJCJ_COSTACK_KB=16 CJCJ_GC_STRESS=1 CJCJ_POISON_SLAB=1 cjHeapSize=64MB \
    LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 30 "$build/stack_slot_args"; then
    echo "PASS stackSlotArgs"
else
    rc=$?
    echo "FAIL stackSlotArgs ($rc)"
    failed=1
fi
# Live managed test: >512B ref-bearing struct ctor & sret0 under GC stress + poison.
"$sdk/bin/cjc" "$root/tests/soundness/reflected_big_sret_gc.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/reflected_big_sret_gc"
if CJCJ_GC_STRESS=1 CJCJ_POISON_SLAB=1 cjHeapSize=64MB \
    LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 30 "$build/reflected_big_sret_gc"; then
    echo "PASS reflectedBigSretGc"
else
    rc=$?
    echo "FAIL reflectedBigSretGc ($rc)"
    failed=1
fi
# Live managed test: syncSleepNanosUnsigned clamps durations > Int64.Max on M:N workers.
"$sdk/bin/cjc" "$root/tests/soundness/sleep_unsigned_clamp.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/sleep_unsigned_clamp"
if LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 10 "$build/sleep_unsigned_clamp"; then
    echo "PASS sleepUnsignedClamp"
else
    rc=$?
    echo "FAIL sleepUnsignedClamp ($rc)"
    failed=1
fi
# Live managed test: FE-emitted non-generic and generic Enum TypeInfo reflection.
"$sdk/bin/cjc" "$root/tests/soundness/enum_reflect.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/enum_reflect"
if LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 10 "$build/enum_reflect"; then
    echo "PASS enumReflect"
else
    rc=$?
    echo "FAIL enumReflect ($rc)"
    failed=1
fi
# Live managed test: strict lockdep must not trap when the collector reuses or moves mutexes.
"$sdk/bin/cjc" "$root/tests/soundness/lockdep_gc_reuse.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/lockdep_gc_reuse"
if CJCJ_RT_LOCKDEP=strict \
    LD_LIBRARY_PATH="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}" \
    timeout 30 "$build/lockdep_gc_reuse"; then
    echo "PASS lockdepGcReuse"
else
    rc=$?
    echo "FAIL lockdepGcReuse ($rc)"
    failed=1
fi
# Live managed tests: reflected throws reach the caller, and OS signals reach
# registered handlers. Each case is "name expected_status binary [argument]".
live_path="$build/out/runtime/lib/linux_x86_64_cjnative:$sdk/runtime/lib/linux_x86_64_cjnative:${LD_LIBRARY_PATH:-}"
"$sdk/bin/cjc" -O0 --output-type=dylib "$root/tests/soundness/throwing_initializer.cj" \
    --output-dir "$build" -o libthrowing_initializer.so
for name in reflect_throw signal_handler local_region reflected_apply_sret reflected_receiver \
    generic_constructor reflected_fields library_init initializer_spawn thread_snapshot \
    foreign_callback finalizer_shutdown c2n_stack_grow heap_exhaustion runtime_telemetry socket_lifecycle; do
    flags=(-O2)
    case $name in
        # Optimized code puts these objects on the stack instead of in a region.
        local_region) flags=(-O0 --experimental --enable-local-mode) ;;
        # Keep dynamic generic dispatch and allocation accounting observable.
        generic_constructor|reflected_*|library_init|runtime_telemetry) flags=(-O0) ;;
    esac
    "$sdk/bin/cjc" "$root/tests/soundness/$name.cj" "${flags[@]}" \
        -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
        --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
        --output-dir "$build" -o "$name"
done
while read -r name want binary arg needle; do
    rc=0
    settings=()
    case $name in
        libraryInit) settings=(LD_LIBRARY_PATH="$build:$live_path") ;;
        threadSnapshot|finalizerShutdown) settings=(cjProcessorNum=4) ;;
        runtimeTelemetry) settings=(cjProcessorNum=2 cjHeapSize=256MB) ;;
        heapMinimum) settings=(cjHeapSize=2MB) ;;
        heapExhaustion) settings=(cjHeapSize=64MB) ;;
        c2nStackGuard) settings=(CJCJ_STACK_GUARD=1) ;;
    esac
    LD_LIBRARY_PATH="$live_path" timeout 60 env "${settings[@]}" "$build/$binary" $arg >"$build/live.log" 2>&1 || rc=$?
    # A fatal throw must name the method that raised it.
    if [[ $rc == "$want" ]] && { [[ -z $needle ]] || {
        grep -q "An exception has occurred:" "$build/live.log" && grep -q "at .*$needle" "$build/live.log"; }; }; then
        echo "PASS $name"
    else
        echo "FAIL $name ($rc, want $want)"
        cat "$build/live.log"
        failed=1
    fi
done <<'CASES'
reflectThrowCaught 0 reflect_throw
reflectThrowUncaught 1 reflect_throw uncaught Target::word
signalHandlerRuns 0 signal_handler
signalHandlerDeclined 143 signal_handler default
signalHandlerThrows 134 signal_handler throws signalHandler
nativeThreadThrows 134 signal_handler native escape
localRegionTasks 0 local_region
localRegionNativeThreads 0 local_region native
reflectedApplySret 0 reflected_apply_sret
reflectedReceiver 0 reflected_receiver
genericConstructor 0 generic_constructor
reflectedFields 0 reflected_fields
libraryInit 0 library_init
initializerSpawn 0 initializer_spawn
threadSnapshot 0 thread_snapshot
foreignCallback 0 foreign_callback
finalizerShutdown 0 finalizer_shutdown
c2nStackGrow 0 c2n_stack_grow
c2nStackGuard 0 c2n_stack_grow
heapMinimum 0 heap_exhaustion minimum
heapExhaustion 0 heap_exhaustion
runtimeTelemetry 0 runtime_telemetry
socketLifecycle 0 socket_lifecycle
CASES
# libc signal functions and runtime handlers, with the runtime linked both ways.
# A static program that defines a libc name calls itself forever.
# The allocation wrappers of this build leave __real_* references in the archive.
mkdir -p "$build/static"
"$sdk/third_party/llvm/bin/llvm-objcopy" --redefine-sym=__real_calloc=calloc --redefine-sym=__real_free=free \
    "$build/out/lib/linux_x86_64_cjnative/libcangjie-runtime.a" "$build/static/libcangjie-runtime.a"
for mode in staticSignalLinkage staticExportedSignalLinkage sharedSignalLinkage; do
    flags=(--static)
    linked="$build/static/libcangjie-runtime.a"
    case $mode in
        staticExported*) flags+=(--link-options=--export-dynamic) ;;
        shared*)
            flags=()
            linked="$build/out/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so" ;;
    esac
    # --trace proves that the linker took this runtime, not the one of the SDK.
    "$sdk/bin/cjc" "$root/tests/soundness/static_signal_linkage.cj" -O2 "${flags[@]}" -L "$(dirname "$linked")" \
        --link-options=--trace --output-dir "$build" -o "$mode" >"$build/link.log" 2>&1 || true
    rc=0
    LD_LIBRARY_PATH="$live_path" timeout -k 1 20 "$build/$mode" >"$build/live.log" 2>&1 || rc=$?
    if [[ $rc == 0 ]] && grep -qF "$linked" "$build/link.log" && grep -qx ok "$build/live.log"; then
        echo "PASS $mode"
    else
        echo "FAIL $mode ($rc)"
        cat "$build/link.log" "$build/live.log"
        failed=1
    fi
done
# Installed-header C consumer for CJThreadKey* and RunCJTaskWithLocal (shared & static).
for mode in taskLocalCApiShared taskLocalCApiStatic; do
    if [[ "$mode" == taskLocalCApiShared ]]; then
        linked="$build/out/runtime/lib/linux_x86_64_cjnative/libcangjie-runtime.so"
        link_args=("$linked" "-Wl,-rpath=$(dirname "$linked")")
    else
        linked="$build/static/libcangjie-runtime.a"
        link_args=("$linked")
    fi
    "$sdk/third_party/llvm/bin/clang" -fuse-ld=lld -Wall -Wextra -I"$root/include" \
        "$root/tests/soundness/task_local_c_api.c" "${link_args[@]}" \
        -Wl,--trace -lpthread -ldl -lm -o "$build/$mode" >"$build/link.log" 2>&1 || true
    rc=0
    LD_LIBRARY_PATH="$live_path" timeout -k 1 20 "$build/$mode" >"$build/live.log" 2>&1 || rc=$?
    if [[ $rc == 0 ]] && grep -qF "$linked" "$build/link.log" && grep -qx ok "$build/live.log"; then
        echo "PASS $mode"
    else
        echo "FAIL $mode ($rc)"
        cat "$build/link.log" "$build/live.log"
        failed=1
    fi
done
# Live managed Cangjie test for CJThreadKey* and RunCJTaskWithLocal.
"$sdk/bin/cjc" "$root/tests/soundness/task_local_live.cj" -O2 \
    -L "$build/out/runtime/lib/linux_x86_64_cjnative" \
    --link-options="-rpath=$build/out/runtime/lib/linux_x86_64_cjnative" \
    -o "$build/task_local_live"
rc=0
LD_LIBRARY_PATH="$live_path" timeout -k 1 20 "$build/task_local_live" >"$build/live.log" 2>&1 || rc=$?
if [[ $rc == 0 ]] && grep -qx ok "$build/live.log"; then
    echo "PASS taskLocalLive"
else
    echo "FAIL taskLocalLive ($rc)"
    cat "$build/live.log"
    failed=1
fi
# A registered handler and a signal sent by another process.
LD_LIBRARY_PATH="$live_path" timeout 60 "$build/signal_handler" external >"$build/live.log" 2>&1 &
waiter=$!
for _ in $(seq 100); do
    grep -q ready "$build/live.log" && break
    sleep 0.1
done
pkill -INT -P "$waiter" || true
rc=0
wait "$waiter" || rc=$?
if [[ $rc == 0 ]]; then
    echo "PASS signalHandlerExternal"
else
    echo "FAIL signalHandlerExternal ($rc)"
    cat "$build/live.log"
    failed=1
fi
exit "$failed"
