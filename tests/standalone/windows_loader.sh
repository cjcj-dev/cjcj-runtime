#!/usr/bin/env bash
# Run with a linked windows-x64 CMake build, MinGW clang/lld and Wine.
set -euo pipefail
lib="$(cd "${1:?pass the windows-x64 build directory}/lib/windows_x86_64_cjnative" && pwd)"
sdk="${CANGJIE_HOME:?set CANGJIE_HOME to the SDK with runtime/include/Cangjie.h}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$lib/libcangjie-runtime.dll" "$work/"
cd "$work"

# Use the real cjstart registration and initializer table. Export only the
# observation function, as a DLL need not export any metadata symbols.
cat > fixture.c <<'C'
static int calls;
static void init(void) { ++calls; }
__attribute__((section(".cjinitF$m"), used)) void (*initializer)(void) = init;
__declspec(dllexport) int count(void) { return calls; }
C
cat > host.c <<'C'
#include <Cangjie.h>
#include <stdio.h>

int main(void) {
    const char *name = "fixture.dll";
    struct RuntimeParam params = {0};
    params.logParam.logLevel = RTLOG_ERROR;
    if (InitCJRuntime(&params) != E_OK) return 1;
    if (LoadCJLibrary(name) != E_OK) return 2;
    int (*count)(void) = (int (*)(void))FindCJSymbol(name, "count");
    if (!count || count() != 0) return 3;
    if (LoadCJLibraryWithInit(name) != E_OK || count() != 1) return 4;
    if (LoadCJLibraryWithInit(name) != E_OK || count() != 1) return 5;
    puts("PASS Windows DLL initializer ran once");
    return 0;
}
C

cc=("${CLANG:-$sdk/third_party/llvm/bin/clang}" --target=x86_64-w64-mingw32 -fuse-ld=lld)
"${cc[@]}" -shared -Wl,-e,__CJ_DllMainCRTStartupV1 fixture.c "$lib/cjstart.o" \
    "$lib/cjstartdllentry.o" "$lib/libcangjie-runtime.dll.a" -o fixture.dll
"${cc[@]}" -I"$sdk/runtime/include" host.c "$lib/libcangjie-runtime.dll.a" -o host.exe
timeout 30 "${WINE:-wine}" host.exe
