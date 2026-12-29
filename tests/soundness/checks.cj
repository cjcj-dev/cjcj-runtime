package rt_api

import rt_sched.{testSchedule, checkCallback, reapCallback}
import rt_mem.rawReadU64
import rt_sys.vmemCommitAnon
import rt_zgc.{zMarkStripeSetCreate, zMarkTlsCreate, zMarkTlsPop, zMarkTlsPush, zMarkTlsFlush,
    zMarkTlsIsEmpty, ZMarkStackEntry, Z_MARK_STACK_FIRST_CAPACITY}

@FastNative
foreign func __real_calloc(count: UIntNative, size: UIntNative): CPointer<UInt8>
@FastNative
foreign func __real_free(ptr: CPointer<UInt8>): Unit

var failAllocation = 0i32
var descriptor = 0u64
var metadata = 0u64
var frees = 0u32

@C
func __wrap_calloc(count: UIntNative, size: UIntNative): CPointer<UInt8> {
    if (failAllocation > 0i32) {
        failAllocation--
        if (failAllocation == 0i32) { return CPointer<UInt8>() }
    }
    return unsafe { __real_calloc(count, size) }
}

@C
func __wrap_free(ptr: CPointer<UInt8>): Unit {
    let addr = UInt64(ptr.toUIntNative())
    if (addr == descriptor) { frees += 1u32 }
    if (addr == metadata) { frees += 2u32 }
    unsafe { __real_free(ptr) }
}

@C
func handleRecycle(): Int32 {
    let sch = testSchedule()
    g_runtimeUsers = 1u32
    g_ctrlSlabAddr = vmemCommitAnon(RT_CTRL_SLAB_BYTES)
    unsafe { rtApiCounterPtr(CNT_INITIALIZED).write(1u64) }
    let slab = apiLiveSlab()
    var i = 0u64
    while (i <= TASK_POOL_DEFAULT_CAP) {
        failAllocation = 1i32
        if (rtApiRunTaskPure(1u64, 0u64, sch, true) != 0u64 || failAllocation != 0i32) { return 1i32 }
        i++
    }
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 0u64) { return 2i32 }
    let slot = rtApiRunTaskPure(1u64, 0u64, sch, true)
    if (slot == 0u64 || g_runtimeUsers != 2u32) { return 3i32 }
    let _ = rtApiLiveReleaseHandle(slot)
    if (rawReadU64(slab + LOFF_TASK_ACTIVE) != 1u64) { return 4i32 }
    let _ = rtApiTaskSlotComplete(slot, 0u64)
    return Int32(rawReadU64(slab + LOFF_TASK_ACTIVE))
}

func checkPublication(rollover: Bool): Bool {
    let stripes = zMarkStripeSetCreate(2u64)
    let tls = zMarkTlsCreate(2u64)
    let count = if (rollover) { Z_MARK_STACK_FIRST_CAPACITY } else { 1u64 }
    var i = 0u64
    while (i < count) {
        let e = ZMarkStackEntry.forObject(8u64 * (i + 1u64), true, true, true, false)
        if (!zMarkTlsPush(tls, stripes, 0u64, e, false)) { return false }
        i++
    }
    failAllocation = 1i32
    let ok = if (rollover) {
        zMarkTlsPush(tls, stripes, 0u64, ZMarkStackEntry(), false)
    } else { zMarkTlsFlush(tls, stripes) }
    if (ok || failAllocation != 0i32 || zMarkTlsIsEmpty(tls)) { return false }
    if (!zMarkTlsFlush(tls, stripes) || !zMarkTlsIsEmpty(tls)) { return false }
    while (i > 0u64) {
        let (found, entry) = zMarkTlsPop(tls, stripes, 0u64)
        if (!found || entry.objectAddress() != 8u64 * i) { return false }
        i--
    }
    return zMarkTlsIsEmpty(tls)
}

@C
func stripeFlush(): Int32 {
    if (!checkPublication(false)) { return 1i32 }
    // Publish stripe zero, fail the second list node, and retry exactly once.
    let stripes = zMarkStripeSetCreate(2u64)
    let tls = zMarkTlsCreate(2u64)
    let e = ZMarkStackEntry.forObject(8u64, true, true, true, false)
    if (!zMarkTlsPush(tls, stripes, 0u64, e, false) ||
        !zMarkTlsPush(tls, stripes, 1u64, e, false)) { return 2i32 }
    failAllocation = 2i32
    if (zMarkTlsFlush(tls, stripes) || zMarkTlsIsEmpty(tls)) { return 3i32 }
    if (!zMarkTlsFlush(tls, stripes) || !zMarkTlsIsEmpty(tls)) { return 4i32 }
    if (!zMarkTlsPop(tls, stripes, 0u64)[0] || !zMarkTlsPop(tls, stripes, 1u64)[0]) { return 5i32 }
    if (zMarkTlsPop(tls, stripes, 0u64)[0] || zMarkTlsPop(tls, stripes, 1u64)[0]) { return 6i32 }
    return 0i32
}

@C
func stripeRollover(): Int32 { return if (checkPublication(true)) { 0i32 } else { 1i32 } }

@C
func callbackReap(): Int32 {
    let sch = testSchedule()
    let (pd, info) = checkCallback(sch)
    if (pd == 0u64 || info == 0u64) { return 1i32 }
    descriptor = pd
    metadata = info
    frees = 0u32
    reapCallback(sch)
    return if (frees == 3u32) { 0i32 } else { 2i32 }
}
