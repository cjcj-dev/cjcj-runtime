/* Installed-header consumer verifying CJThreadKey* thread-specific storage
 * and RunCJTaskWithLocal task-local binding, isolation, and destructors. */
#include <Cangjie.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static CJThreadKey g_key1 = 0;
static CJThreadKey g_key2 = 0;

static atomic_int g_dtor1_count = 0;
static atomic_uint_fast64_t g_dtor1_xor = 0;
static atomic_int g_dtor2_count = 0;
static atomic_uint_fast64_t g_dtor2_xor = 0;

static void dtor1(void* val) {
    /* Slot must already be cleared before the destructor runs. */
    if (CJThreadGetspecific(g_key1) != NULL) {
        fprintf(stderr, "FAIL: dtor1 observed non-null slot value\n");
        _Exit(41);
    }
    atomic_fetch_add(&g_dtor1_count, 1);
    atomic_fetch_xor(&g_dtor1_xor, (uint64_t)(uintptr_t)val);
}

static void dtor2(void* val) {
    if (CJThreadGetspecific(g_key2) != NULL) {
        fprintf(stderr, "FAIL: dtor2 observed non-null slot value\n");
        _Exit(42);
    }
    atomic_fetch_add(&g_dtor2_count, 1);
    atomic_fetch_xor(&g_dtor2_xor, (uint64_t)(uintptr_t)val);
}

struct TaskCtx {
    uintptr_t expect1;
    uintptr_t expect2;
    uintptr_t mutated1;
    uintptr_t expectRet;
    atomic_int* entered;
    atomic_int* mutated;
    int failCode;
};

static void* localTaskFn(void* rawArg) {
    /* First observable operations inside the task read the initial locals. */
    void* got1 = CJThreadGetspecific(g_key1);
    void* got2 = CJThreadGetspecific(g_key2);
    struct TaskCtx* ctx = (struct TaskCtx*)rawArg;

    if ((uintptr_t)got1 != ctx->expect1) {
        ctx->failCode = 10;
        return NULL;
    }
    if ((uintptr_t)got2 != ctx->expect2) {
        ctx->failCode = 11;
        return NULL;
    }

    /* Overlap both tasks so concurrent mutation proves per-task isolation. */
    atomic_fetch_add(ctx->entered, 1);
    for (int spins = 0; spins < 200000 && atomic_load(ctx->entered) < 2; ++spins) {
        sched_yield();
    }

    if (CJThreadSetspecific(g_key1, (void*)ctx->mutated1) != 0) {
        ctx->failCode = 12;
        return NULL;
    }
    atomic_fetch_add(ctx->mutated, 1);
    for (int spins = 0; spins < 200000 && atomic_load(ctx->mutated) < 2; ++spins) {
        sched_yield();
    }

    if ((uintptr_t)CJThreadGetspecific(g_key1) != ctx->mutated1) {
        ctx->failCode = 13;
        return NULL;
    }
    if ((uintptr_t)CJThreadGetspecific(g_key2) != ctx->expect2) {
        ctx->failCode = 14;
        return NULL;
    }
    return (void*)ctx->expectRet;
}

static void* emptyLocalTaskFn(void* rawArg) {
    if (CJThreadGetspecific(g_key1) != NULL || CJThreadGetspecific(g_key2) != NULL) {
        return (void*)(uintptr_t)0xBADu;
    }
    return rawArg;
}

static int fail(int code, const char* msg) {
    fprintf(stderr, "FAIL(%d): %s\n", code, msg);
    return code;
}

int main(void) {
    /* 1. Pre-init lifecycle checks: must reject calls without mutating output. */
    CJThreadKey sentinel = 0xCAFEBABEu;
    if (CJThreadKeyCreate(&sentinel, NULL) == 0 || sentinel != 0xCAFEBABEu) {
        return fail(1, "CJThreadKeyCreate succeeded or mutated key before InitCJRuntime");
    }
    if (CJThreadSetspecific(0, (void*)(uintptr_t)0x1234u) == 0) {
        return fail(2, "CJThreadSetspecific succeeded before InitCJRuntime");
    }
    if (CJThreadGetspecific(0) != NULL) {
        return fail(3, "CJThreadGetspecific returned non-null before InitCJRuntime");
    }
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, NULL, 0) != NULL) {
        return fail(4, "RunCJTaskWithLocal succeeded before InitCJRuntime");
    }

    /* 2. Initialize runtime with at least 2 processors for concurrent task overlap. */
    struct RuntimeParam param;
    memset(&param, 0, sizeof(param));
    param.logParam.logLevel = RTLOG_ERROR;
    param.coParam.processorNum = 2;
    if (InitCJRuntime(&param) != E_OK) {
        return fail(5, "InitCJRuntime failed");
    }

    /* 3. Key creation from sentinels, null output check, and bootstrap TSD round-trip. */
    if (CJThreadKeyCreate(NULL, NULL) == 0) {
        return fail(6, "CJThreadKeyCreate(NULL, ...) succeeded");
    }
    CJThreadKey k1 = 0xDEADBEEFu;
    CJThreadKey k2 = 0xBEEFDEADu;
    if (CJThreadKeyCreate(&k1, dtor1) != 0 || k1 == 0xDEADBEEFu) {
        return fail(7, "CJThreadKeyCreate failed to write k1");
    }
    if (CJThreadKeyCreate(&k2, dtor2) != 0 || k2 == 0xBEEFDEADu || k2 == k1) {
        return fail(8, "CJThreadKeyCreate failed to write distinct k2");
    }
    g_key1 = k1;
    g_key2 = k2;

    if (CJThreadGetspecific(k1) != NULL || CJThreadGetspecific(k2) != NULL) {
        return fail(9, "fresh keys did not read as NULL");
    }
    void* const mainVal = (void*)(uintptr_t)0x11110001u;
    if (CJThreadSetspecific(k1, mainVal) != 0) {
        return fail(10, "CJThreadSetspecific failed on bootstrap thread");
    }
    if (CJThreadGetspecific(k1) != mainVal || CJThreadGetspecific(k2) != NULL) {
        return fail(11, "CJThreadGetspecific round-trip mismatch on bootstrap thread");
    }
    CJThreadKey uncreated = (k1 > k2 ? k1 : k2) + 1u;
    if (CJThreadSetspecific(uncreated, mainVal) == 0 || CJThreadGetspecific(uncreated) != NULL) {
        return fail(12, "uncreated key accepted");
    }
    if (CJThreadSetspecific(999u, mainVal) == 0 || CJThreadGetspecific(999u) != NULL) {
        return fail(13, "out-of-range key accepted");
    }

    /* 4. RunCJTaskWithLocal argument validation. */
    if (RunCJTaskWithLocal(NULL, NULL, NULL, 0) != NULL) {
        return fail(14, "null func accepted");
    }
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, NULL, -1) != NULL) {
        return fail(15, "negative num accepted");
    }
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, NULL, 100) != NULL) {
        return fail(16, "oversized num accepted");
    }
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, NULL, 1) != NULL) {
        return fail(17, "null data with num > 0 accepted");
    }
    struct CJThreadSpecificData badUncreated = { uncreated, (void*)(uintptr_t)0x1u };
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, &badUncreated, 1) != NULL) {
        return fail(18, "uncreated key in RunCJTaskWithLocal accepted");
    }
    struct CJThreadSpecificData badOob = { 99u, (void*)(uintptr_t)0x1u };
    if (RunCJTaskWithLocal(emptyLocalTaskFn, NULL, &badOob, 1) != NULL) {
        return fail(19, "out-of-range key in RunCJTaskWithLocal accepted");
    }

    /* 5. Concurrent RunCJTaskWithLocal: copy-before-publish, first-read visibility,
     *    concurrent mutation/isolation, and destructor execution before GetTaskRet. */
    atomic_int entered = 0;
    atomic_int mutated = 0;
    struct TaskCtx ctxA = {
        0xAAA10001u, 0xAAA20002u, 0xAAA90009u, 0x55550001u, &entered, &mutated, 0
    };
    struct TaskCtx ctxB = {
        0xBBB10001u, 0xBBB20002u, 0xBBB90009u, 0x55550002u, &entered, &mutated, 0
    };
    struct CJThreadSpecificData dataA[2] = {
        { k1, (void*)ctxA.expect1 },
        { k2, (void*)ctxA.expect2 },
    };
    struct CJThreadSpecificData dataB[2] = {
        { k1, (void*)ctxB.expect1 },
        { k2, (void*)ctxB.expect2 },
    };

    CJThreadHandle hA = RunCJTaskWithLocal(localTaskFn, &ctxA, dataA, 2);
    /* Overwrite caller buffer immediately to verify copy-before-publish. */
    memset(dataA, 0xEE, sizeof(dataA));
    if (hA == NULL) {
        return fail(20, "RunCJTaskWithLocal(A) returned NULL");
    }

    CJThreadHandle hB = RunCJTaskWithLocal(localTaskFn, &ctxB, dataB, 2);
    memset(dataB, 0xEE, sizeof(dataB));
    if (hB == NULL) {
        ReleaseHandle(hA);
        return fail(21, "RunCJTaskWithLocal(B) returned NULL");
    }

    void* retA = NULL;
    void* retB = NULL;
    if (GetTaskRet(hA, &retA) != E_OK || GetTaskRet(hB, &retB) != E_OK) {
        ReleaseHandle(hA);
        ReleaseHandle(hB);
        return fail(22, "GetTaskRet failed");
    }
    ReleaseHandle(hA);
    ReleaseHandle(hB);

    if (ctxA.failCode != 0 || (uintptr_t)retA != ctxA.expectRet) {
        return fail(23, "task A observed wrong local data or return value");
    }
    if (ctxB.failCode != 0 || (uintptr_t)retB != ctxB.expectRet) {
        return fail(24, "task B observed wrong local data or return value");
    }
    if (CJThreadGetspecific(k1) != mainVal || CJThreadGetspecific(k2) != NULL) {
        return fail(25, "bootstrap thread TSD was disturbed by tasks");
    }

    if (atomic_load(&g_dtor1_count) != 2 ||
        atomic_load(&g_dtor1_xor) != ((uint64_t)ctxA.mutated1 ^ (uint64_t)ctxB.mutated1)) {
        return fail(26, "dtor1 did not run with both tasks' mutated values");
    }
    if (atomic_load(&g_dtor2_count) != 2 ||
        atomic_load(&g_dtor2_xor) != ((uint64_t)ctxA.expect2 ^ (uint64_t)ctxB.expect2)) {
        return fail(27, "dtor2 did not run with both tasks' initial values");
    }

    /* 6. Zero-local RunCJTaskWithLocal succeeds and leaves keys NULL. */
    void* const zeroArg = (void*)(uintptr_t)0x77770007u;
    CJThreadHandle hZero = RunCJTaskWithLocal(emptyLocalTaskFn, zeroArg, NULL, 0);
    if (hZero == NULL) {
        return fail(28, "RunCJTaskWithLocal(num=0) returned NULL");
    }
    void* retZero = NULL;
    if (GetTaskRet(hZero, &retZero) != E_OK || retZero != zeroArg) {
        ReleaseHandle(hZero);
        return fail(29, "RunCJTaskWithLocal(num=0) returned wrong result");
    }
    ReleaseHandle(hZero);
    if (atomic_load(&g_dtor1_count) != 2 || atomic_load(&g_dtor2_count) != 2) {
        return fail(30, "destructors ran for null slots");
    }

    /* 7. Key exhaustion: allocate until full, then verify failure leaves sentinel intact. */
    int created = 2;
    CJThreadKey extra = 0;
    while (created < 64) {
        CJThreadKey probe = 0x55AA55AAu;
        int rc = CJThreadKeyCreate(&probe, NULL);
        if (rc != 0) {
            if (probe != 0x55AA55AAu) {
                return fail(31, "exhausted CJThreadKeyCreate mutated output key");
            }
            break;
        }
        if (probe == 0x55AA55AAu) {
            return fail(32, "CJThreadKeyCreate succeeded without writing key");
        }
        extra = probe;
        created++;
    }
    (void)extra;
    if (created < 8 || created >= 64) {
        return fail(33, "unexpected CJThreadKey capacity");
    }

    /* 8. Shutdown and post-fini lifecycle check. */
    if (FiniCJRuntime() != E_OK) {
        return fail(34, "FiniCJRuntime failed");
    }
    sentinel = 0xCAFEBABEu;
    if (CJThreadKeyCreate(&sentinel, NULL) == 0 || sentinel != 0xCAFEBABEu) {
        return fail(35, "CJThreadKeyCreate succeeded after FiniCJRuntime");
    }
    if (CJThreadSetspecific(k1, mainVal) == 0 || CJThreadGetspecific(k1) != NULL) {
        return fail(36, "TSD set/get worked after FiniCJRuntime");
    }

    puts("ok");
    return 0;
}
