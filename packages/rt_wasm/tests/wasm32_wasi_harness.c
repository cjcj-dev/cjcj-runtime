// Freestanding wasm32-wasi Linear-Memory Harness for Pure-Cangjie `rt_wasm`
//
// Links directly against `librt_wasm.a` + `wasm_alloc_test.o` + WASI libc (`crt1-command.o -lc`)
// with ZERO `libcangjie-runtime.a`, ZERO `CjWasmHeap.c`, and ZERO `libcangjie-std-core.a`.
//
// Provides:
//   1. Real WebAssembly `memory.grow(0, pages)` / `memory.size(0)` bridge for T12 direct mode.
//   2. Minimal temporary stubs for PR-1 (`__cj_root_top`) and PR-4 (`CPointer<T>`/`sizeOf<T>`
//      and unreachable package-init symbols) until `--freestanding` + `@RuntimeFn` land in cjcj.
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

// Minimal host seam for the canonical selfhost runtime sources. The production
// runtime supplies these from CjWasmSelfhostShim.c; this freestanding package
// harness supplies only the non-GC hooks needed by the focused ABI tests.
void cjw_selfhost_fail(uint32_t errCode, int32_t exitCode)
{
    fprintf(stderr, "selfhost failure %u\n", errCode);
    _Exit(exitCode);
}
void cjw_selfhost_heap_ready(void) {}
uint32_t cjw_selfhost_memory_grow(uint32_t pages)
{
    size_t old = __builtin_wasm_memory_grow(0, (size_t)pages);
    return old == (size_t)-1 ? 0xFFFFFFFFu : (uint32_t)old;
}
uint32_t cjw_selfhost_memory_size(void) { return (uint32_t)__builtin_wasm_memory_size(0); }
uint32_t cjw_selfhost_env(uint32_t which) { (void)which; return 0; }
uint64_t cjw_selfhost_now_us(void) { return 0; }
void cjw_selfhost_invoke_finalizer(uint32_t obj, uint32_t method) { (void)obj; (void)method; }
void cjw_selfhost_gc_hook(int32_t phase) { (void)phase; }
uint32_t cjw_selfhost_alloc_redzone(uint32_t size) { (void)size; return 0; }
bool cjw_in_exclusive_scope(void) { return false; }
void *cjw_context(void) { return NULL; }
void cjw_trace_contexts(void (*chain)(uint32_t), void (*root)(uint32_t, uint32_t))
{
    (void)chain; (void)root;
}
void cjw_trace_suspended(void (*chain)(uint32_t), void (*root)(uint32_t, uint32_t))
{
    (void)chain; (void)root;
}

// ---- 1. Real Wasm32 Linear Memory Bridge (memory.grow / memory.size) --------
static uint32_t wasm32_memory_grow_bridge(uint32_t pages) {
    size_t old = __builtin_wasm_memory_grow(0, (size_t)pages);
    return (old == (size_t)-1) ? 0xFFFFFFFFu : (uint32_t)old;
}

static uint32_t wasm32_memory_size_bridge(void) {
    return (uint32_t)__builtin_wasm_memory_size(0);
}

// ---- 2. Minimal PR-1 / PR-4 Freestanding Runtime Stubs ----------------------
uint32_t __cj_root_top = 0;

// CPointer<T> & sizeOf<T> helpers (exact wasm32 ABI matching std.core):
//   - TypeInfo.kind is int8_t @ +4 (< 0 means reference type of size 4B on wasm32)
//   - TypeInfo.size is uint32_t @ +8
//   - TypeInfo.typeArgs is TypeInfo** @ +32 (for CPointer<T>, typeArgs[0] is T.ti)
static uint32_t ti_byte_size(const uint8_t *ti) {
    int8_t kind = *(const int8_t *)(ti + 4);
    if (kind < 0) return 4u;
    return *(const uint32_t *)(ti + 8);
}

uint32_t _CNat6sizeOfIG_Hv(const void *ti) {
    return ti_byte_size((const uint8_t *)ti);
}

uint32_t _CNatXPG_12toUIntNativeHv(uint32_t ptr, const void *ti) {
    (void)ti;
    return ptr;
}

uint32_t _CNatXPG_6isNullHv(uint32_t ptr, const void *ti) {
    (void)ti;
    return (ptr == 0u) ? 1u : 0u;
}

uint32_t _CNatXPG_plHl(uint32_t ptr, int64_t idx, const void *cptr_ti) {
    const uint8_t *const *typeArgs = *(const uint8_t *const *const *)((const uint8_t *)cptr_ti + 32);
    uint32_t elemSize = ti_byte_size(typeArgs[0]);
    return ptr + (uint32_t)((uint64_t)idx * (uint64_t)elemSize);
}

void CJ_MCC_StackCheck(void) {}

// Minimal 56-byte Wasm32 TypeInfo/TypeTemplate stubs (only offset +8 = size is read)
typedef struct { uint32_t w[14]; } WasmFakeTi;
WasmFakeTi UInt8_ti    __asm__("UInt8.ti")    = {{0, 0, 1}};
WasmFakeTi UInt16_ti   __asm__("UInt16.ti")   = {{0, 0, 2}};
WasmFakeTi UInt32_ti   __asm__("UInt32.ti")   = {{0, 0, 4}};
WasmFakeTi UInt64_ti   __asm__("UInt64.ti")   = {{0, 0, 8}};
WasmFakeTi Int8_ti     __asm__("Int8.ti")     = {{0, 0, 1}};
WasmFakeTi Int32_ti    __asm__("Int32.ti")    = {{0, 0, 4}};
WasmFakeTi Int64_ti    __asm__("Int64.ti")    = {{0, 0, 8}};
WasmFakeTi Unit_ti     __asm__("Unit.ti")     = {{0, 0, 0}};
WasmFakeTi CPointer_tt __asm__("CPointer.tt") = {{0, 0, 4}};
WasmFakeTi CFunc_tt    __asm__("CFunc.tt")    = {{0, 0, 4}};
WasmFakeTi RawArray_tt __asm__("RawArray.tt") = {{0, 0, 4}};

// Unreachable package-init / EH symbols referenced only by compiler-emitted package metadata
void     _CGPatifHv(void) {}
void     _CGPatiiHv(void) {}
void     _CGPatilHv(void) {}
void     CJ_MRT_PreInitializePackage(uint32_t a) { (void)a; }
uint32_t CJ_MCC_PackageInitBegin(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    (void)a; (void)b; (void)c; (void)d; return 0;
}
void     CJ_MCC_PackageInitComplete(uint32_t a) { (void)a; }
void     CJ_MCC_PackageInitFail(uint32_t a, uint32_t b) { (void)a; (void)b; }
void     CJ_MCC_PackageInitAbort(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    (void)a; (void)b; (void)c; (void)d;
}
uint32_t CJ_MCC_ReadStaticRef(uint32_t a) { (void)a; return 0; }
void     CJ_MCC_WriteStaticRef(uint32_t a, uint32_t b) { (void)a; (void)b; }
uint32_t rt_CreateOverflowException_msg(uint32_t a) __asm__("rt$CreateOverflowException_msg");
uint32_t rt_CreateOverflowException_msg(uint32_t a) { (void)a; abort(); }
uint32_t rt_CreateArithmeticException_msg(uint32_t a) __asm__("rt$CreateArithmeticException_msg");
uint32_t rt_CreateArithmeticException_msg(uint32_t a) { (void)a; abort(); }
uint32_t CJ_MCC_GetExceptionWrapper(void) { return 0; }
uint32_t CJ_MCC_GetTypeForAny(uint32_t a) { (void)a; return 0; }
uint32_t CJ_MCC_GetTypeName(uint32_t a) { (void)a; return 0; }
uint32_t CJ_MCC_PostThrowException(uint32_t a) { (void)a; return 0; }
void     CJ_MCC_ThrowException(uint32_t a) { (void)a; }
void     CJ_MCC_WasmRethrow(void) {}
uint32_t _CNat20reportResetFailureV1HCNat3AnyEPhPuPu(
    uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    (void)a; (void)b; (void)c; (void)d; return 0;
}

// ---- 3. Pure-Cangjie `rt_wasm` Test Suite Entry Points ----------------------
extern int32_t rt_wasm_run_all_tests(void);
extern int32_t rt_wasm_run_direct_wasm_mem_test(
    uint32_t (*growFn)(uint32_t),
    uint32_t (*sizeFn)(void),
    uint32_t staticBase,
    uint32_t staticLimit);
extern int64_t rt_wasm_get_pass_count(void);
extern int64_t rt_wasm_get_fail_count(void);

// crt1-command.o invokes __main_void directly, avoiding collision with Cangjie's generated `main`.
int __main_void(void) {
    // Scenarios T1..T11 (78 assertions) using calloc-backed Wasm32 linear memory
    int32_t fail1 = rt_wasm_run_all_tests();

    // Scenario T12 (6 assertions) using DIRECT Wasm32 linear memory (g_memBase == 0,
    // real `__builtin_wasm_memory_grow(0, pages)` growing Wasm linear memory 0!).
    void *staticBuf = calloc(1, 65536);
    if (!staticBuf) {
        fprintf(stderr, "FATAL: failed to allocate static scratch buffer for T12\n");
        return 2;
    }
    uint32_t staticBase = (uint32_t)(uintptr_t)staticBuf;
    uint32_t staticLimit = staticBase + 65536u;
    int32_t fail2 = rt_wasm_run_direct_wasm_mem_test(
        wasm32_memory_grow_bridge,
        wasm32_memory_size_bridge,
        staticBase,
        staticLimit);
    free(staticBuf);

    int64_t totalPass = rt_wasm_get_pass_count();
    int64_t totalFail = rt_wasm_get_fail_count();
    printf("rt_wasm wasm32-wasi live (T1..T12, direct memory.grow, 0 CjWasmHeap.c): %lld passed, %lld failed\n",
           (long long)totalPass, (long long)totalFail);
    return (fail1 == 0 && fail2 == 0 && totalFail == 0) ? 0 : 1;
}
