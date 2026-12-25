// Layer 1c (`rt_loader`) — TypeInfo / TypeTemplate / GC-root / global-init table access.
//
// Layout anchors:
//   - `ObjectModel/MClass.h:1331-1368` (`TypeInfo`, 96 B: typeInfoName@0, type@8, flag@9,
//      fieldNum@10, instanceSize@12, gctib@16, uuid@24, align@28, typeArgsNum@29,
//      validInheritNum@30, fieldOffsets@32, sourceGeneric@40, typeArgs@48, fields@56,
//      superTypeInfo@64, vExtensionDataStart@72, mTableDesc@80, reflectInfo@88)
//   - `ObjectModel/MClass.h:1014-1040` (`TypeTemplate`, 64 B: name@0, type@8, flag@9,
//      fieldNum@10, typeArgsNum@12, fieldFns@16, superFn@24, finalizerMethod@32,
//      reflectInfo@40, vExtensionDataStart@48, validInheritNum@56)
//   - `Loader/BinaryFile/CjFile/CjFile.cpp:82-86` (gcRootSize = bytes / sizeof(ArchUInt))
//   - `Loader/BinaryFile/CjFile/CjFile.cpp:226-236` (`GetGlobalInitFunc`: non-null Uptr array)

package rt_loader

import rt_mem.{rawReadU8, rawReadU64}

public const TYPE_INFO_BYTES: UInt64 = 96u64
public const TYPE_TEMPLATE_BYTES: UInt64 = 64u64

public const TI_OFF_NAME: UInt64 = 0u64
public const TI_OFF_TYPE: UInt64 = 8u64
public const TI_OFF_FLAG: UInt64 = 9u64
public const TI_OFF_FIELD_NUM: UInt64 = 10u64
public const TI_OFF_INSTANCE_SIZE: UInt64 = 12u64
public const TI_OFF_GCTIB: UInt64 = 16u64
public const TI_OFF_UUID: UInt64 = 24u64
public const TI_OFF_ALIGN: UInt64 = 28u64
public const TI_OFF_TYPE_ARGS_NUM: UInt64 = 29u64
public const TI_OFF_VALID_INHERIT_NUM: UInt64 = 30u64
public const TI_OFF_FIELD_OFFSETS: UInt64 = 32u64
public const TI_OFF_SOURCE_GENERIC: UInt64 = 40u64
public const TI_OFF_TYPE_ARGS: UInt64 = 48u64
public const TI_OFF_FIELDS: UInt64 = 56u64
public const TI_OFF_SUPER: UInt64 = 64u64
public const TI_OFF_VEXT: UInt64 = 72u64
public const TI_OFF_MTABLE_DESC: UInt64 = 80u64
public const TI_OFF_REFLECT: UInt64 = 88u64

public const TT_OFF_NAME: UInt64 = 0u64

// Table kinds accepted by the name-lookup helpers.
public const LOADER_KIND_TYPE_INFO: Int32 = 0i32
public const LOADER_KIND_TYPE_TEMPLATE: Int32 = 1i32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func kindTable(kind: Int32): Int64 {
    return if (kind == LOADER_KIND_TYPE_TEMPLATE) { CJ_TABLE_TYPE_TEMPLATE } else { CJ_TABLE_TYPE_INFO }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func kindStride(kind: Int32): UInt64 {
    return if (kind == LOADER_KIND_TYPE_TEMPLATE) { TYPE_TEMPLATE_BYTES } else { TYPE_INFO_BYTES }
}

// Number of whole records in an image's TypeInfo / TypeTemplate table.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageRecordCount(hdr: UInt64, kind: Int32): UInt64 {
    return cjHeaderTable(hdr, kindTable(kind)).size() / kindStride(kind)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageRecordAt(hdr: UInt64, kind: Int32, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, kindTable(kind))
    if (i >= r.size() / kindStride(kind)) {
        return 0u64
    }
    return r.begin + i * kindStride(kind)
}

// Compares the NUL-terminated C string at `cstr` with `name[0..len)` exactly.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cstrEquals(cstr: UInt64, name: CPointer<UInt8>, len: Int64): Bool {
    if (cstr == 0u64) {
        return false
    }
    var k: Int64 = 0
    while (k < len) {
        if (rawReadU8(cstr + UInt64(k)) != unsafe { name.read(k) }) {
            return false
        }
        k = k + 1
    }
    return rawReadU8(cstr + UInt64(len)) == 0u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageFindRecordByName(hdr: UInt64, kind: Int32, name: CPointer<UInt8>, len: Int64): UInt64 {
    let n = cjImageRecordCount(hdr, kind)
    var i = 0u64
    while (i < n) {
        let rec = cjImageRecordAt(hdr, kind, i)
        if (cstrEquals(rawReadU64(rec + TI_OFF_NAME), name, len)) {
            return rec
        }
        i = i + 1u64
    }
    return 0u64
}

// Searches every live image (registration order) for a TypeInfo / TypeTemplate by exact name.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderFindRecordByName(kind: Int32, name: CPointer<UInt8>, len: Int64): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES) {
        let hdr = rawReadU64(loaderSlotAddr(reg, i) + SLOT_OFF_HEADER)
        if (hdr != 0u64) {
            let rec = cjImageFindRecordByName(hdr, kind, name, len)
            if (rec != 0u64) {
                return rec
            }
        }
        i = i + 1
    }
    return 0u64
}

// True when `addr` is the start of a TypeInfo record inside some live image's TypeInfo table.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIsStaticTypeInfo(addr: UInt64): Bool {
    let reg = loaderRegistry()
    if (reg == 0u64 || addr == 0u64) {
        return false
    }
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES) {
        let hdr = rawReadU64(loaderSlotAddr(reg, i) + SLOT_OFF_HEADER)
        if (hdr != 0u64) {
            let r = cjHeaderTable(hdr, CJ_TABLE_TYPE_INFO)
            if (r.contains(addr) && (addr - r.begin) % TYPE_INFO_BYTES == 0u64) {
                return true
            }
        }
        i = i + 1
    }
    return false
}

// Static GC roots of an image: `count` slots of `ArchUInt` starting at `begin`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGcRootCount(hdr: UInt64): UInt64 {
    return cjHeaderTable(hdr, CJ_TABLE_GC_ROOT).size() / 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGcRootSlot(hdr: UInt64, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, CJ_TABLE_GC_ROOT)
    if (i >= r.size() / 8u64) {
        return 0u64
    }
    return r.begin + i * 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGlobalInitCount(hdr: UInt64): UInt64 {
    return cjHeaderTable(hdr, CJ_TABLE_GLOBAL_INIT_FUNC).size() / 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGlobalInitFunc(hdr: UInt64, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, CJ_TABLE_GLOBAL_INIT_FUNC)
    if (i >= r.size() / 8u64) {
        return 0u64
    }
    return rawReadU64(r.begin + i * 8u64)
}
