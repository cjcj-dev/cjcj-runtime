// Convert native scheduler records into the managed values expected by
// std.core. The intrinsic arguments describe the array types to allocate.
package rt_api

import rt_asm.asmCallFn3WithTls
import rt_eh.{ehGetImplicitExceptionRaiser, ehMccDecodeStackTraceRaw}
import rt_loader.loaderFindFuncDesc
import rt_mem.{rawReadU8, rawReadU64, rawWriteU64}
import rt_obj.ARRAY_HEADER_SIZE
import rt_sched.{
    CJTHREAD_NAME_SIZE, TSNAP_BYTES, TSNAP_OFF_ID, TSNAP_OFF_STATE, TSNAP_OFF_NAME_PTR,
    TSNAP_OFF_FRAME_COUNT, TSNAP_OFF_PCS_ADDR, schedLiveMccGetCurrentThreadSnapshot
}
import rt_zgc_cycle.{
    zCaptureThreadSnapshots, zMccNewArray, zMccWriteRefField, zRootGet, zRootSet,
    zRuntimeBoundHeap, zRuntimeCurrentMutator
}

// std.core.ThreadSnapshotInfo. The platform ABI supplies the hidden result
// pointer for dumpCurrentThreadInfo. Array elements use the same field order.
@C
public struct RtThreadSnapshot {
    public var name: UInt64 = 0u64
    public var id: UInt64 = 0u64
    public var trace: UInt64 = 0u64
    public var state: UInt64 = 0u64
}

// Slot 0 belongs to the carrier. Keep partially built arrays rooted across
// allocating calls and reload them before storing colored heap references.
const SNAPSHOTS_ROOT = 1u64
const TRACE_ROOT = 2u64
const SNAPSHOT_SIZE = 32u64
const TRACE_DATA_SIZE = 32u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func snapshotFrame(m: UInt64, offset: UInt64, ip: UInt64, byteTi: UInt64): Bool {
    var buffers = VArray<UInt8, $1536>(repeat: 0u8)
    var meta = VArray<UInt64, $4>(repeat: 0u64)
    let buf = UInt64(unsafe { CPointer<UInt8>(inout buffers).toUIntNative() })
    let info = UInt64(unsafe { CPointer<UInt64>(inout meta).toUIntNative() })
    let _ = ehMccDecodeStackTraceRaw(ip, 0u64, 0u64, buf, 512, buf + 512u64, 512, buf + 1024u64, 512, info)
    var i = 0i64
    while (i < 3) {
        let bytes = traceBytes(byteTi, buf + UInt64(i) * 512u64, meta[i + 1])
        if (bytes == 0u64) { return false }
        let trace = zRootGet(m, TRACE_ROOT)
        let _ = zMccWriteRefField(bytes, trace, trace + offset + UInt64(i) * 8u64)
        i++
    }
    rawWriteU64(zRootGet(m, TRACE_ROOT) + offset + 24u64, meta[0])
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func makeSnapshot(m: UInt64, record: UInt64, traceTi: UInt64, byteTi: UInt64): RtThreadSnapshot {
    var result = RtThreadSnapshot()
    let pcs = rawReadU64(record + TSNAP_OFF_PCS_ADDR)
    let count = rawReadU64(record + TSNAP_OFF_FRAME_COUNT)
    // Stack-map rows are indexed by the exact return PC. Skip native frames.
    var n = 0u64
    var i = 0u64
    while (i < count) {
        let ip = rawReadU64(pcs + i * 8u64)
        if (loaderFindFuncDesc(ip) != 0u64) {
            rawWriteU64(pcs + n * 8u64, ip)
            n++
        }
        i++
    }
    let trace = zMccNewArray(traceTi, Int64(n))
    if (trace == 0u64) { return result }
    zRootSet(m, TRACE_ROOT, trace)
    i = 0u64
    while (i < n) {
        let offset = UInt64(ARRAY_HEADER_SIZE) + i * TRACE_DATA_SIZE
        if (!snapshotFrame(m, offset, rawReadU64(pcs + i * 8u64), byteTi)) {
            zRootSet(m, TRACE_ROOT, 0u64)
            return result
        }
        i++
    }
    let name = rawReadU64(record + TSNAP_OFF_NAME_PTR)
    var len = 0u64
    while (name != 0u64 && len < CJTHREAD_NAME_SIZE && rawReadU8(name + len) != 0u8) { len++ }
    result.name = traceBytes(byteTi, name, len)
    result.id = rawReadU64(record + TSNAP_OFF_ID)
    result.trace = zRootGet(m, TRACE_ROOT)
    result.state = rawReadU64(record + TSNAP_OFF_STATE)
    zRootSet(m, TRACE_ROOT, 0u64)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func snapshotAllocationFailure(): Unit {
    let raiser = ehGetImplicitExceptionRaiser()
    if (raiser != 0u64) {
        let _ = asmCallFn3WithTls(raiser, 2u64, 0u64, 0u64, unsafe { rtCarrierTls() })
    }
    unsafe { abort() }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtGetCurrentThreadSnapshot(traceTi: UInt64, byteTi: UInt64): RtThreadSnapshot {
    var record = VArray<UInt64, $6>(repeat: 0u64)
    var pcs = VArray<UInt64, $64>(repeat: 0u64)
    let data = UInt64(unsafe { CPointer<UInt64>(inout record).toUIntNative() })
    let frames = UInt64(unsafe { CPointer<UInt64>(inout pcs).toUIntNative() })
    let _ = schedLiveMccGetCurrentThreadSnapshot(data, frames, 64)
    let result = makeSnapshot(zRuntimeCurrentMutator(zRuntimeBoundHeap()), data, traceTi, byteTi)
    if (result.name == 0u64) { snapshotAllocationFailure() }
    return result
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtGetAllThreadSnapshot(arrayTi: UInt64, traceTi: UInt64, byteTi: UInt64): UInt64 {
    let m = zRuntimeCurrentMutator(zRuntimeBoundHeap())
    let (data, count) = zCaptureThreadSnapshots(m)
    if (data == 0u64) { snapshotAllocationFailure() }
    let array = zMccNewArray(arrayTi, Int64(count))
    zRootSet(m, SNAPSHOTS_ROOT, array)
    var i = 0u64
    while (array != 0u64 && i < count) {
        let item = makeSnapshot(m, data + i * TSNAP_BYTES, traceTi, byteTi)
        if (item.name == 0u64) { break }
        let owner = zRootGet(m, SNAPSHOTS_ROOT)
        let dst = owner + UInt64(ARRAY_HEADER_SIZE) + i * SNAPSHOT_SIZE
        let _ = zMccWriteRefField(item.name, owner, dst)
        rawWriteU64(dst + 8u64, item.id)
        let _ = zMccWriteRefField(item.trace, owner, dst + 16u64)
        rawWriteU64(dst + 24u64, item.state)
        i++
    }
    unsafe { free(data) }
    let result = zRootGet(m, SNAPSHOTS_ROOT)
    zRootSet(m, SNAPSHOTS_ROOT, 0u64)
    if (result == 0u64 || i != count) { snapshotAllocationFailure() }
    return result
}
