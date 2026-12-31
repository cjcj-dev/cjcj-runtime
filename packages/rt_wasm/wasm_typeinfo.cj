// Pure-Cangjie Wasm32 TypeInfo, Generic Instantiation, Subtyping, Interface VMT & Tuple Queries
// Direct 1:1 port of runtime/src/wasm/CjWasmRuntime.c:218-935 (0 .c/.cpp files).
package rt_wasm

// ---- Additional TypeKind & ABI Constants (CjWasmRuntime.c:236-265) ----------
public const CJW_KIND_FUNC: Int8 = -125i8
public const CJW_KIND_TEMP_ENUM: Int8 = -124i8
public const CJW_KIND_FOREIGN_PROXY: Int8 = -122i8
public const CJW_KIND_EXPORTED_REF: Int8 = -121i8
public const CJW_KIND_FINALREF_CLASS: Int8 = -120i8
public const CJW_KIND_CSTRING: Int8 = 17i8
public const CJW_KIND_CPOINTER: Int8 = 18i8
public const CJW_KIND_CFUNC: Int8 = 19i8
public const CJW_KIND_MAX: Int8 = 24i8

public const CJW_SYNC_FLAGS: UInt8 = 0x3Cu8 // (1<<2)|(1<<3)|(1<<4)|(1<<5)
public const CJW_SYNC_OBJECT_SIZE: UInt32 = 168u32
public const CJW_RC_TYPEQUERY: Int32 = 137i32
public const CJW_ED_FT_UPDATED: UInt8 = 0x06u8

// CjwTI 32-bit offsets (total 56 bytes)
public const CJW_TI_NAME_OFFSET: UInt32 = 0u32
public const CJW_TI_UUID_OFFSET: UInt32 = 16u32
public const CJW_TI_ALIGN_OFFSET: UInt32 = 20u32
public const CJW_TI_INHERITNUM_OFFSET: UInt32 = 22u32
public const CJW_TI_TYPEARGS_OFFSET: UInt32 = 32u32
public const CJW_TI_EXTDEF_OFFSET: UInt32 = 44u32
public const CJW_TI_MTABLE_OFFSET: UInt32 = 48u32
public const CJW_TI_REFLECT_OFFSET: UInt32 = 52u32

// CjwTT 32-bit offsets (total 36 bytes)
public const CJW_TT_NAME_OFFSET: UInt32 = 0u32
public const CJW_TT_KIND_OFFSET: UInt32 = 4u32
public const CJW_TT_FLAG_OFFSET: UInt32 = 5u32
public const CJW_TT_FIELDSNUM_OFFSET: UInt32 = 6u32
public const CJW_TT_TYPEARGSNUM_OFFSET: UInt32 = 8u32
public const CJW_TT_FIELDSFNS_OFFSET: UInt32 = 12u32
public const CJW_TT_SUPERFN_OFFSET: UInt32 = 16u32
public const CJW_TT_REFLECT_OFFSET: UInt32 = 24u32
public const CJW_TT_EXTDEF_OFFSET: UInt32 = 28u32
public const CJW_TT_INHERITNUM_OFFSET: UInt32 = 32u32

// CjwExtData 32-bit offsets (packed align 4, total 24 bytes)
public const CJW_ED_ARGNUM_OFFSET: UInt32 = 0u32
public const CJW_ED_IS_ITF_TI_OFFSET: UInt32 = 4u32
public const CJW_ED_FLAG_OFFSET: UInt32 = 5u32
public const CJW_ED_FTSIZE_OFFSET: UInt32 = 6u32
public const CJW_ED_TARGET_OFFSET: UInt32 = 8u32
public const CJW_ED_INTERFACE_OFFSET: UInt32 = 12u32
public const CJW_ED_WHERE_OFFSET: UInt32 = 16u32
public const CJW_ED_FUNCTABLE_OFFSET: UInt32 = 20u32

// ---- Basic TypeInfo Queries --------------------------------------------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetTypeForAny(obj: UInt32): UInt32 {
    return if (obj != 0u32) { cjwObjTi(obj) } else { 0u32 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetObjClass(obj: UInt32): UInt32 {
    return if (obj != 0u32) { cjwObjTi(obj) } else { 0u32 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetTypeName(ti: UInt32): UInt32 {
    return if (ti != 0u32) { wasmReadU32(ti + CJW_TI_NAME_OFFSET) } else { 0u32 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_IsWrapperClassForAutoEnv(ti: UInt32): Bool {
    if (ti == 0u32) { return false }
    let nameAddr = wasmReadU32(ti + CJW_TI_NAME_OFFSET)
    if (nameAddr == 0u32) { return false }
    let namePtr = wasmMemPtr(nameAddr)
    let suffix = unsafe { strchr(namePtr, 58i32) } // ':'
    if (suffix.isNull()) { return false }
    // Check ":$Cw$" (5 bytes: 58, 36, 67, 119, 36)
    unsafe {
        return suffix.read(0) == 58u8 &&
            suffix.read(1) == 36u8 &&
            suffix.read(2) == 67u8 &&
            suffix.read(3) == 119u8 &&
            suffix.read(4) == 36u8
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isClassLike(k: Int8): Bool {
    return k == CJW_KIND_CLASS || k == CJW_KIND_WEAKREF ||
        k == CJW_KIND_FINALREF_CLASS || k == CJW_KIND_FOREIGN_PROXY ||
        k == CJW_KIND_EXPORTED_REF
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func alignUpU32(v: UInt32, a: UInt32): UInt32 {
    if (a <= 1u32) { return v }
    return ((v + a - 1u32) / a) * a
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func sameType(a: UInt32, b: UInt32): Bool {
    if (a == b) { return true }
    if (a == 0u32 || b == 0u32) { return false }
    let kA = cjwTiKind(a)
    let kB = cjwTiKind(b)
    if (kA != kB) { return false }
    if (kA == CJW_KIND_RAWARRAY || kA == CJW_KIND_CPOINTER) {
        let elemA = cjwTiSuper(a)
        let elemB = cjwTiSuper(b)
        return elemA != 0u32 && elemB != 0u32 && sameType(elemA, elemB)
    }
    if (kA == CJW_KIND_VARRAY) {
        if (wasmReadU16(a + CJW_TI_FIELDNUM_OFFSET) != wasmReadU16(b + CJW_TI_FIELDNUM_OFFSET)) {
            return false
        }
        let elemA = cjwTiSuper(a)
        let elemB = cjwTiSuper(b)
        return elemA != 0u32 && elemB != 0u32 && sameType(elemA, elemB)
    }
    let nA = wasmReadU8(a + CJW_TI_TYPEARGNUM_OFFSET)
    let nB = wasmReadU8(b + CJW_TI_TYPEARGNUM_OFFSET)
    if (nA == 0u8 || nA != nB) { return false }
    let sgA = wasmReadU32(a + CJW_TI_SOURCE_GENERIC_OFFSET)
    let sgB = wasmReadU32(b + CJW_TI_SOURCE_GENERIC_OFFSET)
    if (sgA == 0u32 || sgA != sgB) { return false }
    let argsA = wasmReadU32(a + CJW_TI_TYPEARGS_OFFSET)
    let argsB = wasmReadU32(b + CJW_TI_TYPEARGS_OFFSET)
    if (argsA == 0u32 || argsB == 0u32) { return false }
    var i: UInt32 = 0u32
    while (i < UInt32(nA)) {
        if (!sameType(wasmReadU32(argsA + i * 4u32), wasmReadU32(argsB + i * 4u32))) {
            return false
        }
        i += 1u32
    }
    return true
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func typeSize(ti: UInt32): UInt32 {
    let k = cjwTiKind(ti)
    if (k == CJW_KIND_NOTHING || k == CJW_KIND_UNIT) { return 0u32 }
    if (k < 0i8) {
        if (k == CJW_KIND_GENERIC_TI || k == CJW_KIND_GENERIC_CUSTOM) {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
            return 0u32
        }
        return 4u32
    }
    let fieldsNum = UInt32(wasmReadU16(ti + CJW_TI_FIELDNUM_OFFSET))
    if (k == CJW_KIND_ENUM && fieldsNum == 0u32) {
        return cjwTiSize(ti)
    }
    if (k == CJW_KIND_ENUM || k == CJW_KIND_STRUCT || k == CJW_KIND_TUPLE) {
        var total: UInt32 = 0u32
        let fields = wasmReadU32(ti + CJW_TI_FIELDS_OFFSET)
        var i: UInt32 = 0u32
        while (i < fieldsNum) {
            let f = wasmReadU32(fields + i * 4u32)
            let fk = cjwTiKind(f)
            if (fk != CJW_KIND_NOTHING && fk != CJW_KIND_UNIT) {
                let fa = if (fk < 0i8) { 4u32 } else { UInt32(wasmReadU8(f + CJW_TI_ALIGN_OFFSET)) }
                total = alignUpU32(total, fa)
                total += typeSize(f)
            }
            i += 1u32
        }
        return alignUpU32(total, UInt32(wasmReadU8(ti + CJW_TI_ALIGN_OFFSET)))
    }
    if (k == CJW_KIND_VARRAY) {
        let comp = cjwTiSuper(ti)
        if (comp == 0u32) {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
            return 0u32
        }
        let a = if (cjwTiKind(comp) < 0i8) { 4u32 } else { UInt32(wasmReadU8(comp + CJW_TI_ALIGN_OFFSET)) }
        let csize = typeSize(comp)
        var total: UInt32 = 0u32
        var i: UInt32 = 0u32
        while (i < fieldsNum) {
            total = alignUpU32(total, a) + csize
            i += 1u32
        }
        return alignUpU32(total, a)
    }
    if (k >= CJW_KIND_MAX) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    return cjwTiSize(ti)
}

// ---- Runtime Generic TypeInfo Cache (64 buckets, CjWasmRuntime.c:309-434) ----
@C
struct CjwInstEntry {
    var tt: UInt32 = 0u32
    var argc: UInt32 = 0u32
    var args: UInt32 = 0u32
    var ti: UInt32 = 0u32
    var exactHash: UInt32 = 0u32
    var next1: UInt32 = 0u32
}

const CJW_INST_BUCKETS: UInt32 = 64u32
var g_insts: UInt32 = 0u32
var g_instCount: UInt32 = 0u32
var g_instCap: UInt32 = 0u32
var g_instBuckets: UInt32 = 0u32 // [64] UInt32

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ensureInstBuckets(): CPointer<UInt32> {
    if (g_instBuckets == 0u32) {
        let p = unsafe { calloc(UIntNative(CJW_INST_BUCKETS), sizeOf<UInt32>()) }
        if (p.isNull()) {
            cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
            return CPointer<UInt32>()
        }
        g_instBuckets = UInt32(p.toUIntNative())
    }
    return CPointer<UInt32>(wasmMemPtr(g_instBuckets))
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func hashInstExact(tt: UInt32, argc: UInt32, args: UInt32): UInt32 {
    var h = (tt * 2654435761u32) ^ argc
    var i: UInt32 = 0u32
    while (i < argc) {
        h = (h ^ wasmReadU32(args + i * 4u32)) * 2246822519u32
        i += 1u32
    }
    return h ^ (h >> 16u32)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func findInst(tt: UInt32, argc: UInt32, args: UInt32, hash: UInt32): UInt32 {
    if (g_instCount == 0u32 || g_insts == 0u32) { return 0u32 }
    unsafe {
        let buckets = ensureInstBuckets()
        let insts = CPointer<CjwInstEntry>(wasmMemPtr(g_insts))
        var cur = buckets.read(Int64(hash & (CJW_INST_BUCKETS - 1u32)))
        while (cur != 0u32) {
            let e = insts.read(Int64(cur - 1u32))
            if (e.exactHash == hash && e.tt == tt && e.argc == argc) {
                var j: UInt32 = 0u32
                while (j < argc && wasmReadU32(e.args + j * 4u32) == wasmReadU32(args + j * 4u32)) {
                    j += 1u32
                }
                if (j == argc) { return e.ti }
            }
            cur = e.next1
        }
        var i: UInt32 = 0u32
        while (i < g_instCount) {
            let e = insts.read(Int64(i))
            if (e.tt == tt && e.argc == argc) {
                var j: UInt32 = 0u32
                while (j < argc && sameType(wasmReadU32(e.args + j * 4u32), wasmReadU32(args + j * 4u32))) {
                    j += 1u32
                }
                if (j == argc) { return e.ti }
            }
            i += 1u32
        }
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func buildInstName(tt: UInt32, argc: UInt32, args: UInt32): UInt32 {
    let ttName = wasmReadU32(tt + CJW_TT_NAME_OFFSET)
    let ttNamePtr = wasmMemPtr(ttName)
    var n = if (ttName != 0u32) { UInt32(unsafe { strlen(ttNamePtr) }) } else { 0u32 } + 3u32
    var i: UInt32 = 0u32
    while (i < argc) {
        let argTi = wasmReadU32(args + i * 4u32)
        let argName = if (argTi != 0u32) { wasmReadU32(argTi + CJW_TI_NAME_OFFSET) } else { 0u32 }
        if (argName != 0u32) {
            n += UInt32(unsafe { strlen(wasmMemPtr(argName)) }) + 1u32
        } else {
            n += 2u32
        }
        i += 1u32
    }
    let buf = unsafe { calloc(UIntNative(n), 1) }
    if (buf.isNull()) {
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        return 0u32
    }
    let dst = CPointer<UInt8>(buf)
    var pos: Int64 = 0
    if (ttName != 0u32) {
        let len = Int64(unsafe { strlen(ttNamePtr) })
        unsafe { let _ = memcpy(CPointer<Unit>(dst), CPointer<Unit>(ttNamePtr), UIntNative(len)) }
        pos += len
    }
    unsafe { dst.write(pos, 60u8) } // '<'
    pos += 1
    i = 0u32
    while (i < argc) {
        if (i != 0u32) {
            unsafe { dst.write(pos, 44u8) } // ','
            pos += 1
        }
        let argTi = wasmReadU32(args + i * 4u32)
        let argName = if (argTi != 0u32) { wasmReadU32(argTi + CJW_TI_NAME_OFFSET) } else { 0u32 }
        if (argName != 0u32) {
            let p = wasmMemPtr(argName)
            let len = Int64(unsafe { strlen(p) })
            unsafe { let _ = memcpy(CPointer<Unit>(dst + pos), CPointer<Unit>(p), UIntNative(len)) }
            pos += len
        }
        i += 1u32
    }
    unsafe {
        dst.write(pos, 62u8) // '>'
        dst.write(pos + 1, 0u8)
    }
    return UInt32(buf.toUIntNative())
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetOrCreateTypeInfo(typeTemplate: UInt32, argSize: UInt32, typeArgs: UInt32): UInt32 {
    unsafe { cjw_heap_lock() }
    let exactHash = hashInstExact(typeTemplate, argSize, typeArgs)
    let found = findInst(typeTemplate, argSize, typeArgs, exactHash)
    if (found != 0u32) {
        unsafe { cjw_heap_unlock() }
        return found
    }
    let ttKind = wasmReadI8(typeTemplate + CJW_TT_KIND_OFFSET)
    if (ttKind == CJW_KIND_VARRAY) {
        unsafe { cjw_heap_unlock() }
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    var fieldNum = UInt32(wasmReadU16(typeTemplate + CJW_TT_FIELDSNUM_OFFSET))
    var typeArgNum = UInt32(wasmReadU16(typeTemplate + CJW_TT_TYPEARGSNUM_OFFSET))
    if (ttKind == CJW_KIND_CFUNC) {
        typeArgNum = argSize
    } else if (ttKind == CJW_KIND_TUPLE || ttKind == CJW_KIND_FUNC || ttKind == CJW_KIND_RAWARRAY) {
        fieldNum = argSize
        typeArgNum = argSize
    }
    if (typeArgNum > 255u32 || fieldNum > 65535u32) {
        unsafe { cjw_heap_unlock() }
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    let needsFields = ttKind != CJW_KIND_RAWARRAY && ttKind != CJW_KIND_CPOINTER && ttKind != CJW_KIND_CFUNC
    let tiPtr = unsafe { calloc(1, UIntNative(CJW_TI_STRUCT_SIZE)) }
    let argCountAlloc = if (argSize != 0u32) { argSize } else { 1u32 }
    let argCopyPtr = unsafe { calloc(UIntNative(argCountAlloc), 4) }
    var offsPtr = CPointer<Unit>()
    var fldsPtr = CPointer<Unit>()
    if (needsFields) {
        let fAlloc = if (fieldNum != 0u32) { fieldNum } else { 1u32 }
        offsPtr = unsafe { calloc(UIntNative(fAlloc), 4) }
        fldsPtr = unsafe { calloc(UIntNative(fAlloc), 4) }
    }
    if (tiPtr.isNull() || argCopyPtr.isNull() || (needsFields && (offsPtr.isNull() || fldsPtr.isNull()))) {
        unsafe {
            if (!tiPtr.isNull()) { free(tiPtr) }
            if (!argCopyPtr.isNull()) { free(argCopyPtr) }
            if (!offsPtr.isNull()) { free(offsPtr) }
            if (!fldsPtr.isNull()) { free(fldsPtr) }
            cjw_heap_unlock()
        }
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        return 0u32
    }
    let nameAddr = buildInstName(typeTemplate, argSize, typeArgs)
    if (nameAddr == 0u32) {
        unsafe {
            free(tiPtr)
            free(argCopyPtr)
            if (!offsPtr.isNull()) { free(offsPtr) }
            if (!fldsPtr.isNull()) { free(fldsPtr) }
            cjw_heap_unlock()
        }
        return 0u32
    }
    let ti = UInt32(tiPtr.toUIntNative())
    let argCopy = UInt32(argCopyPtr.toUIntNative())
    if (argSize != 0u32) {
        unsafe { let _ = memcpy(argCopyPtr, CPointer<Unit>(wasmMemPtr(typeArgs)), UIntNative(argSize * 4u32)) }
    }
    wasmWriteU32(ti + CJW_TI_NAME_OFFSET, nameAddr)
    wasmWriteI8(ti + CJW_TI_KIND_OFFSET, ttKind)
    var flag = wasmReadU8(typeTemplate + CJW_TT_FLAG_OFFSET)
    if (wasmReadU32(typeTemplate + CJW_TT_FINALIZER_OFFSET) != 0u32) {
        flag |= CJW_FLAG_HAS_FINALIZER_BIT
    }
    wasmWriteU8(ti + CJW_TI_FLAG_OFFSET, flag)
    wasmWriteU16(ti + CJW_TI_FIELDNUM_OFFSET, UInt16(fieldNum))
    wasmWriteU8(ti + CJW_TI_TYPEARGNUM_OFFSET, UInt8(typeArgNum))
    wasmWriteU16(ti + CJW_TI_INHERITNUM_OFFSET, wasmReadU16(typeTemplate + CJW_TT_INHERITNUM_OFFSET))
    wasmWriteU32(ti + CJW_TI_EXTDEF_OFFSET, wasmReadU32(typeTemplate + CJW_TT_EXTDEF_OFFSET))
    wasmWriteU32(ti + CJW_TI_SOURCE_GENERIC_OFFSET, typeTemplate)
    wasmWriteU32(ti + CJW_TI_TYPEARGS_OFFSET, argCopy)
    var offsAddr: UInt32 = 0u32
    var fldsAddr: UInt32 = 0u32
    if (needsFields) {
        offsAddr = UInt32(offsPtr.toUIntNative())
        fldsAddr = UInt32(fldsPtr.toUIntNative())
        wasmWriteU32(ti + CJW_TI_OFFSETS_OFFSET, offsAddr)
        wasmWriteU32(ti + CJW_TI_FIELDS_OFFSET, fldsAddr)
    }

    unsafe {
        let buckets = ensureInstBuckets()
        if (buckets.isNull()) {
            free(CPointer<Unit>(wasmMemPtr(nameAddr)))
            free(tiPtr)
            free(argCopyPtr)
            if (!offsPtr.isNull()) { free(offsPtr) }
            if (!fldsPtr.isNull()) { free(fldsPtr) }
            cjw_heap_unlock()
            return 0u32
        }
        if (g_instCount == g_instCap) {
            let nextCap = if (g_instCap != 0u32) { g_instCap * 2u32 } else { 64u32 }
            let grown = realloc(CPointer<Unit>(wasmMemPtr(g_insts)), UIntNative(nextCap) * sizeOf<CjwInstEntry>())
            if (grown.isNull()) {
                free(CPointer<Unit>(wasmMemPtr(nameAddr)))
                free(tiPtr)
                free(argCopyPtr)
                if (!offsPtr.isNull()) { free(offsPtr) }
                if (!fldsPtr.isNull()) { free(fldsPtr) }
                cjw_heap_unlock()
                cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                return 0u32
            }
            g_insts = UInt32(grown.toUIntNative())
            g_instCap = nextCap
        }
        let bucket = Int64(exactHash & (CJW_INST_BUCKETS - 1u32))
        var entry = CjwInstEntry()
        entry.tt = typeTemplate
        entry.argc = argSize
        entry.args = argCopy
        entry.ti = ti
        entry.exactHash = exactHash
        entry.next1 = buckets.read(bucket)
        CPointer<CjwInstEntry>(wasmMemPtr(g_insts)).write(Int64(g_instCount), entry)
        g_instCount += 1u32
        buckets.write(bucket, g_instCount)
    }

    if (ttKind == CJW_KIND_RAWARRAY || ttKind == CJW_KIND_CPOINTER) {
        let elemTi = if (argSize != 0u32 && typeArgs != 0u32) { wasmReadU32(typeArgs) } else { 0u32 }
        wasmWriteU32(ti + CJW_TI_SUPER_OFFSET, elemTi)
        wasmWriteU32(ti + CJW_TI_SIZE_OFFSET, 4u32)
        wasmWriteU8(ti + CJW_TI_ALIGN_OFFSET, 4u8)
        unsafe { cjw_heap_unlock() }
        return ti
    }
    if (ttKind == CJW_KIND_CFUNC) {
        wasmWriteU32(ti + CJW_TI_SIZE_OFFSET, 4u32)
        wasmWriteU8(ti + CJW_TI_ALIGN_OFFSET, 4u8)
        unsafe { cjw_heap_unlock() }
        return ti
    }

    var offset: UInt32 = 0u32
    var align: UInt32 = 1u32
    var hasRef: UInt8 = 0u8
    let fromArgs = ttKind == CJW_KIND_TUPLE || ttKind == CJW_KIND_FUNC
    let fieldsFns = wasmReadU32(typeTemplate + CJW_TT_FIELDSFNS_OFFSET)
    var f: UInt32 = 0u32
    while (f < fieldNum) {
        let fti = if (fromArgs) {
            wasmReadU32(typeArgs + f * 4u32)
        } else {
            let fnAddr = wasmReadU32(fieldsFns + f * 4u32)
            let genFn = CFunc<(Int32, UInt32) -> UInt32>(wasmMemPtr(fnAddr))
            unsafe { genFn(Int32(argSize), typeArgs) }
        }
        wasmWriteU32(fldsAddr + f * 4u32, fti)
        let fk = cjwTiKind(fti)
        if (fk != CJW_KIND_NOTHING && fk != CJW_KIND_UNIT) {
            if (fk < 0i8 || (cjwTiFlag(fti) & CJW_FLAG_HAS_REF_FIELD_BIT) != 0u8) {
                hasRef = 1u8
            }
            let fa = if (fk < 0i8) { 4u32 } else { UInt32(wasmReadU8(fti + CJW_TI_ALIGN_OFFSET)) }
            offset = alignUpU32(offset, fa)
            wasmWriteU32(offsAddr + f * 4u32, offset)
            if (fa > align) { align = fa }
            offset += typeSize(fti)
        }
        f += 1u32
    }
    if (hasRef != 0u8) {
        flag |= CJW_FLAG_HAS_REF_FIELD_BIT
        wasmWriteU8(ti + CJW_TI_FLAG_OFFSET, flag)
    }
    wasmWriteU8(ti + CJW_TI_ALIGN_OFFSET, if (ttKind < 0i8) { 4u8 } else { UInt8(align) })
    let instanceSize = alignUpU32(offset, align)
    let finalSize = if ((flag & CJW_SYNC_FLAGS) != 0u8) { CJW_SYNC_OBJECT_SIZE - 8u32 } else { instanceSize }
    wasmWriteU32(ti + CJW_TI_SIZE_OFFSET, finalSize)

    let superFnAddr = wasmReadU32(typeTemplate + CJW_TT_SUPERFN_OFFSET)
    let superTi = if (superFnAddr != 0u32) {
        let superFn = CFunc<(Int32, UInt32) -> UInt32>(wasmMemPtr(superFnAddr))
        unsafe { superFn(Int32(argSize), typeArgs) }
    } else {
        0u32
    }
    wasmWriteU32(ti + CJW_TI_SUPER_OFFSET, superTi)
    unsafe { cjw_heap_unlock() }
    return ti
}

// ---- Extension Data & Cross-Package Registry (CjWasmRuntime.c:527-765) -------
@C
struct CjwExtDefTable {
    var defs: UInt32 = 0u32
    var count: UInt32 = 0u32
}

var g_extDefTables: UInt32 = 0u32
var g_extDefTableNum: UInt32 = 0u32
var g_extDefTableCap: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_WasmRegisterExtensionDefs(defs: UInt32, count: UInt32): Unit {
    if (defs == 0u32 || count == 0u32) { return }
    unsafe { cjw_heap_lock() }
    unsafe {
        if (g_extDefTables != 0u32) {
            let tbls = CPointer<CjwExtDefTable>(wasmMemPtr(g_extDefTables))
            var i: UInt32 = 0u32
            while (i < g_extDefTableNum) {
                let t = tbls.read(Int64(i))
                if (t.defs == defs && t.count == count) {
                    cjw_heap_unlock()
                    return
                }
                i += 1u32
            }
        }
        if (g_extDefTableNum == g_extDefTableCap) {
            let nextCap = if (g_extDefTableCap == 0u32) { 16u32 } else { g_extDefTableCap * 2u32 }
            let grown = realloc(CPointer<Unit>(wasmMemPtr(g_extDefTables)), UIntNative(nextCap) * sizeOf<CjwExtDefTable>())
            if (grown.isNull()) {
                cjw_heap_unlock()
                cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                return
            }
            g_extDefTables = UInt32(grown.toUIntNative())
            g_extDefTableCap = nextCap
        }
        var entry = CjwExtDefTable()
        entry.defs = defs
        entry.count = count
        CPointer<CjwExtDefTable>(wasmMemPtr(g_extDefTables)).write(Int64(g_extDefTableNum), entry)
        g_extDefTableNum += 1u32
    }
    unsafe { cjw_heap_unlock() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_init_static_generic_tis(tis: UInt32, count: UInt32): Unit {
    if (tis == 0u32 || count == 0u32) { return }
    unsafe { cjw_heap_lock() }
    var i: UInt32 = 0u32
    while (i < count) {
        let ti = wasmReadU32(tis + i * 4u32)
        if (ti != 0u32 && wasmReadU32(ti + CJW_TI_EXTDEF_OFFSET) == 0u32) {
            let k = cjwTiKind(ti)
            let isGeneric = wasmReadU8(ti + CJW_TI_TYPEARGNUM_OFFSET) != 0u8 ||
                k == CJW_KIND_RAWARRAY || k == CJW_KIND_VARRAY || k == CJW_KIND_CPOINTER
            let sg = wasmReadU32(ti + CJW_TI_SOURCE_GENERIC_OFFSET)
            if (isGeneric && sg != 0u32) {
                wasmWriteU32(ti + CJW_TI_EXTDEF_OFFSET, wasmReadU32(sg + CJW_TT_EXTDEF_OFFSET))
            }
        }
        i += 1u32
    }
    unsafe { cjw_heap_unlock() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edTypeArgsAddr(resolveTi: UInt32): UInt32 {
    let k = cjwTiKind(resolveTi)
    if (k == CJW_KIND_RAWARRAY || k == CJW_KIND_CPOINTER) {
        return resolveTi + CJW_TI_SUPER_OFFSET
    }
    return wasmReadU32(resolveTi + CJW_TI_TYPEARGS_OFFSET)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edTypeArgsCount(resolveTi: UInt32): UInt32 {
    let k = cjwTiKind(resolveTi)
    if (k == CJW_KIND_RAWARRAY || k == CJW_KIND_CPOINTER) { return 1u32 }
    return UInt32(wasmReadU8(resolveTi + CJW_TI_TYPEARGNUM_OFFSET))
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edTargetsType(ed: UInt32, cur: UInt32): Bool {
    let argNum = wasmReadU32(ed + CJW_ED_ARGNUM_OFFSET)
    let target = wasmReadU32(ed + CJW_ED_TARGET_OFFSET)
    if (argNum == 0u32) {
        return target == cur || sameType(target, cur)
    }
    let sg = wasmReadU32(cur + CJW_TI_SOURCE_GENERIC_OFFSET)
    return sg != 0u32 && target == sg
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func extDataList(ti: UInt32): UInt32 {
    let own = wasmReadU32(ti + CJW_TI_EXTDEF_OFFSET)
    if (own != 0u32) { return own }
    if (wasmReadU8(ti + CJW_TI_TYPEARGNUM_OFFSET) != 0u8) {
        let sg = wasmReadU32(ti + CJW_TI_SOURCE_GENERIC_OFFSET)
        if (sg != 0u32) { return wasmReadU32(sg + CJW_TT_EXTDEF_OFFSET) }
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func extDataChainLen(ti: UInt32): UInt32 {
    if (wasmReadU32(ti + CJW_TI_EXTDEF_OFFSET) != 0u32) {
        return UInt32(wasmReadU16(ti + CJW_TI_INHERITNUM_OFFSET)) & 0x7FFFu32
    }
    if (wasmReadU8(ti + CJW_TI_TYPEARGNUM_OFFSET) != 0u8) {
        let sg = wasmReadU32(ti + CJW_TI_SOURCE_GENERIC_OFFSET)
        if (sg != 0u32) {
            return UInt32(wasmReadU16(sg + CJW_TT_INHERITNUM_OFFSET)) & 0x7FFFu32
        }
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edMatchesWhere(ed: UInt32, cur: UInt32): Bool {
    let whereFnAddr = wasmReadU32(ed + CJW_ED_WHERE_OFFSET)
    if (whereFnAddr == 0u32) { return true }
    let argc = edTypeArgsCount(cur)
    let args = edTypeArgsAddr(cur)
    let whereFn = CFunc<(Int32, UInt32) -> UInt32>(wasmMemPtr(whereFnAddr))
    return (unsafe { whereFn(Int32(argc), args) } & 1u32) != 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edInterface(ed: UInt32, argc: UInt32, args: UInt32): UInt32 {
    let itfField = wasmReadU32(ed + CJW_ED_INTERFACE_OFFSET)
    if (wasmReadU8(ed + CJW_ED_IS_ITF_TI_OFFSET) != 0u8) {
        return itfField
    }
    let fnPtr = CFunc<(Int32, UInt32) -> UInt32>(wasmMemPtr(itfField))
    return unsafe { fnPtr(Int32(argc), args) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func edProvides(ed: UInt32, argc: UInt32, args: UInt32, itf: UInt32): Bool {
    let whereFnAddr = wasmReadU32(ed + CJW_ED_WHERE_OFFSET)
    if (whereFnAddr != 0u32) {
        let whereFn = CFunc<(Int32, UInt32) -> UInt32>(wasmMemPtr(whereFnAddr))
        if ((unsafe { whereFn(Int32(argc), args) } & 1u32) == 0u32) {
            return false
        }
    }
    let edItf = edInterface(ed, argc, args)
    return edItf == itf || sameType(edItf, itf)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func findOuterExtData(cur: UInt32, argc: UInt32, args: UInt32, itf: UInt32): UInt32 {
    if (g_extDefTableNum == 0u32 || g_extDefTables == 0u32) { return 0u32 }
    unsafe {
        let tbls = CPointer<CjwExtDefTable>(wasmMemPtr(g_extDefTables))
        var t: UInt32 = 0u32
        while (t < g_extDefTableNum) {
            let tbl = tbls.read(Int64(t))
            var i: UInt32 = 0u32
            while (i < tbl.count) {
                let ed = wasmReadU32(tbl.defs + i * 4u32)
                if (ed != 0u32 && edTargetsType(ed, cur) && edProvides(ed, argc, args, itf)) {
                    return ed
                }
                i += 1u32
            }
            t += 1u32
        }
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func findExtData(ti: UInt32, itf: UInt32): UInt32 {
    var cur = ti
    while (cur != 0u32) {
        let v = extDataList(cur)
        let classChain = extDataChainLen(cur)
        let args = edTypeArgsAddr(cur)
        let argc = edTypeArgsCount(cur)
        if (v != 0u32) {
            var i: UInt32 = 0u32
            while (true) {
                let ed = wasmReadU32(v + i * 4u32)
                if (ed == 0u32) { break }
                if (i >= classChain && !edTargetsType(ed, cur)) { break }
                if (edProvides(ed, argc, args, itf)) { return ed }
                i += 1u32
            }
        }
        let outer = findOuterExtData(cur, argc, args, itf)
        if (outer != 0u32) { return outer }
        let ck = cjwTiKind(cur)
        if (ck == CJW_KIND_RAWARRAY || ck == CJW_KIND_CPOINTER) { break }
        cur = if (isClassLike(ck)) { cjwTiSuper(cur) } else { 0u32 }
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isStdCoreAnyName(nameAddr: UInt32): Bool {
    if (nameAddr == 0u32) { return false }
    // "std.core:Any\0" (12 chars)
    let p = wasmMemPtr(nameAddr)
    unsafe {
        return p.read(0) == 115u8 && p.read(1) == 116u8 && p.read(2) == 100u8 &&
            p.read(3) == 46u8 && p.read(4) == 99u8 && p.read(5) == 111u8 &&
            p.read(6) == 114u8 && p.read(7) == 101u8 && p.read(8) == 58u8 &&
            p.read(9) == 65u8 && p.read(10) == 110u8 && p.read(11) == 121u8 &&
            p.read(12) == 0u8
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isSubTypeLocked(t: UInt32, sup: UInt32): UInt8 {
    if (sameType(t, sup)) { return 1u8 }
    if (t == 0u32 || sup == 0u32) { return 0u8 }
    let tk = cjwTiKind(t)
    let sk = cjwTiKind(sup)
    if (tk == CJW_KIND_NOTHING) { return 1u8 }
    if (sk == CJW_KIND_TUPLE) {
        let tn = wasmReadU16(t + CJW_TI_FIELDNUM_OFFSET)
        let sn = wasmReadU16(sup + CJW_TI_FIELDNUM_OFFSET)
        if (tk != CJW_KIND_TUPLE || tn != sn) { return 0u8 }
        let tf = wasmReadU32(t + CJW_TI_FIELDS_OFFSET)
        let sf = wasmReadU32(sup + CJW_TI_FIELDS_OFFSET)
        if (tn > 0u16 && (tf == 0u32 || sf == 0u32)) { return 0u8 }
        var idx: UInt32 = 0u32
        while (idx < UInt32(tn)) {
            if (isSubTypeLocked(wasmReadU32(tf + idx * 4u32), wasmReadU32(sf + idx * 4u32)) == 0u8) {
                return 0u8
            }
            idx += 1u32
        }
        return 1u8
    }
    if (sk == CJW_KIND_FUNC) {
        let tClosure = if (tk == CJW_KIND_FUNC) { t } else if (isClassLike(tk)) { cjwTiSuper(t) } else { 0u32 }
        if (tClosure == 0u32 || cjwTiKind(tClosure) != CJW_KIND_FUNC) { return 0u8 }
        let tcArgs = wasmReadU32(tClosure + CJW_TI_TYPEARGS_OFFSET)
        let sArgs = wasmReadU32(sup + CJW_TI_TYPEARGS_OFFSET)
        if (wasmReadU8(tClosure + CJW_TI_TYPEARGNUM_OFFSET) < 1u8 ||
            wasmReadU8(sup + CJW_TI_TYPEARGNUM_OFFSET) < 1u8 ||
            tcArgs == 0u32 || sArgs == 0u32) {
            return 0u8
        }
        let thisFn = wasmReadU32(tcArgs)
        let thatFn = wasmReadU32(sArgs)
        if (thisFn == 0u32 || thatFn == 0u32) { return 0u8 }
        let n = wasmReadU8(thisFn + CJW_TI_TYPEARGNUM_OFFSET)
        let thisFnArgs = wasmReadU32(thisFn + CJW_TI_TYPEARGS_OFFSET)
        let thatFnArgs = wasmReadU32(thatFn + CJW_TI_TYPEARGS_OFFSET)
        if (n == 0u8 || n != wasmReadU8(thatFn + CJW_TI_TYPEARGNUM_OFFSET) ||
            thisFnArgs == 0u32 || thatFnArgs == 0u32) {
            return 0u8
        }
        if (isSubTypeLocked(wasmReadU32(thisFnArgs), wasmReadU32(thatFnArgs)) == 0u8) {
            return 0u8
        }
        var idx: UInt32 = 1u32
        while (idx < UInt32(n)) {
            if (isSubTypeLocked(wasmReadU32(thatFnArgs + idx * 4u32), wasmReadU32(thisFnArgs + idx * 4u32)) == 0u8) {
                return 0u8
            }
            idx += 1u32
        }
        return 1u8
    }
    if (isClassLike(sk)) {
        if (!isClassLike(tk)) {
            if (tk == CJW_KIND_INTERFACE || tk == CJW_KIND_GENERIC_TI ||
                tk == CJW_KIND_GENERIC_CUSTOM || tk >= CJW_KIND_MAX) {
                cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
            }
            return 0u8
        }
        var c = cjwTiSuper(t)
        while (c != 0u32) {
            if (sameType(c, sup)) { return 1u8 }
            c = if (isClassLike(cjwTiKind(c))) { cjwTiSuper(c) } else { 0u32 }
        }
        return 0u8
    }
    if (sk == CJW_KIND_INTERFACE) {
        if (tk == CJW_KIND_TEMP_ENUM && cjwTiSuper(t) != 0u32) {
            return isSubTypeLocked(cjwTiSuper(t), sup)
        }
        if (isStdCoreAnyName(wasmReadU32(sup + CJW_TI_NAME_OFFSET))) { return 1u8 }
        if (tk == CJW_KIND_GENERIC_TI || tk == CJW_KIND_GENERIC_CUSTOM || tk >= CJW_KIND_MAX) {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
            return 0u8
        }
        return if (findExtData(t, sup) != 0u32) { 1u8 } else { 0u8 }
    }
    if (sk == CJW_KIND_GENERIC_TI || sk == CJW_KIND_GENERIC_CUSTOM || sk >= CJW_KIND_MAX) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
    }
    return 0u8
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_IsSubType(typeInfo: UInt32, superTypeInfo: UInt32): UInt8 {
    unsafe { cjw_heap_lock() }
    let r = isSubTypeLocked(typeInfo, superTypeInfo)
    unsafe { cjw_heap_unlock() }
    return r
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func tryUpdateExtData(ti: UInt32, itf: UInt32, ed: UInt32): Unit {
    let flag = wasmReadU8(ed + CJW_ED_FLAG_OFFSET)
    if ((flag & CJW_ED_FT_UPDATED) == CJW_ED_FT_UPDATED || ti == itf) { return }
    if (!edTargetsType(ed, ti)) {
        var s = if (isClassLike(cjwTiKind(ti))) { cjwTiSuper(ti) } else { 0u32 }
        while (s != 0u32) {
            if (edTargetsType(ed, s)) {
                tryUpdateExtData(s, itf, ed)
                return
            }
            s = if (isClassLike(cjwTiKind(s))) { cjwTiSuper(s) } else { 0u32 }
        }
    }
    let iv = extDataList(itf)
    let itfChain = extDataChainLen(itf)
    if (iv == 0u32 || (cjwTiKind(itf) != CJW_KIND_INTERFACE && itfChain == 0u32)) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return
    }
    let itfEd = if (cjwTiKind(itf) == CJW_KIND_INTERFACE) {
        wasmReadU32(iv)
    } else {
        wasmReadU32(iv + (itfChain - 1u32) * 4u32)
    }
    if (itfEd == 0u32) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return
    }
    let ftSize = UInt32(wasmReadU16(ed + CJW_ED_FTSIZE_OFFSET))
    let itfFtSize = UInt32(wasmReadU16(itfEd + CJW_ED_FTSIZE_OFFSET))
    if (ftSize > itfFtSize) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return
    }
    if (ftSize < itfFtSize) {
        var source = itfEd
        var s = if (isClassLike(cjwTiKind(ti))) { cjwTiSuper(ti) } else { 0u32 }
        while (s != 0u32) {
            if (!sameType(s, ti) && !sameType(s, itf)) {
                let edOfSuper = findExtData(s, itf)
                if (edOfSuper != 0u32 && edOfSuper != ed) {
                    if ((wasmReadU8(edOfSuper + CJW_ED_FLAG_OFFSET) & CJW_ED_FT_UPDATED) != CJW_ED_FT_UPDATED) {
                        tryUpdateExtData(s, itf, edOfSuper)
                    }
                    source = edOfSuper
                    break
                }
            }
            s = if (isClassLike(cjwTiKind(s))) { cjwTiSuper(s) } else { 0u32 }
        }
        if (source == itfEd) {
            let v = extDataList(ti)
            let classChain = extDataChainLen(ti)
            let args = edTypeArgsAddr(ti)
            let argc = edTypeArgsCount(ti)
            if (v != 0u32) {
                var i: UInt32 = 0u32
                while (true) {
                    let superEd = wasmReadU32(v + i * 4u32)
                    if (superEd == 0u32) { break }
                    if (i >= classChain && !edTargetsType(superEd, ti)) { break }
                    if ((wasmReadU8(superEd + CJW_ED_FLAG_OFFSET) & 0x80u8) != 0u8 && edMatchesWhere(superEd, ti)) {
                        let superTi = edInterface(superEd, argc, args)
                        if (superTi != 0u32 && !sameType(superTi, ti) && !sameType(superTi, itf)) {
                            let edOfSuper = findExtData(superTi, itf)
                            if (edOfSuper != 0u32 && edOfSuper != ed) {
                                if ((wasmReadU8(edOfSuper + CJW_ED_FLAG_OFFSET) & CJW_ED_FT_UPDATED) != CJW_ED_FT_UPDATED) {
                                    tryUpdateExtData(superTi, itf, edOfSuper)
                                }
                                source = edOfSuper
                                break
                            }
                        }
                    }
                    i += 1u32
                }
            }
        }
        if (UInt32(wasmReadU16(source + CJW_ED_FTSIZE_OFFSET)) < itfFtSize) {
            cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
            return
        }
        let hasOuterTiFast = (flag & 1u8) != 0u8
        let tableSlots = if (hasOuterTiFast) { itfFtSize * 2u32 } else { itfFtSize }
        let allocSlots = if (tableSlots != 0u32) { tableSlots } else { 1u32 }
        let newFtPtr = unsafe { calloc(UIntNative(allocSlots), 4) }
        if (newFtPtr.isNull()) {
            cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
            return
        }
        let newFt = UInt32(newFtPtr.toUIntNative())
        let oldFt = wasmReadU32(ed + CJW_ED_FUNCTABLE_OFFSET)
        let srcFt = wasmReadU32(source + CJW_ED_FUNCTABLE_OFFSET)
        if (ftSize > 0u32) {
            unsafe { let _ = memcpy(newFtPtr, CPointer<Unit>(wasmMemPtr(oldFt)), UIntNative(ftSize * 4u32)) }
        }
        unsafe {
            let _ = memcpy(
                CPointer<Unit>(wasmMemPtr(newFt + ftSize * 4u32)),
                CPointer<Unit>(wasmMemPtr(srcFt + ftSize * 4u32)),
                UIntNative((itfFtSize - ftSize) * 4u32)
            )
        }
        if (hasOuterTiFast && ftSize > 0u32) {
            unsafe {
                let _ = memcpy(
                    CPointer<Unit>(wasmMemPtr(newFt + itfFtSize * 4u32)),
                    CPointer<Unit>(wasmMemPtr(oldFt + ftSize * 4u32)),
                    UIntNative(ftSize * 4u32)
                )
            }
        }
        wasmWriteU32(ed + CJW_ED_FUNCTABLE_OFFSET, newFt)
        wasmWriteU16(ed + CJW_ED_FTSIZE_OFFSET, UInt16(itfFtSize))
    }
    wasmWriteU8(ed + CJW_ED_FLAG_OFFSET, flag | CJW_ED_FT_UPDATED)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_UpdateVMT(ti: UInt32, itf: UInt32, extensionData: UInt32): Unit {
    unsafe { cjw_heap_lock() }
    tryUpdateExtData(ti, itf, extensionData)
    unsafe { cjw_heap_unlock() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func getMTableLocked(ti: UInt32, itf: UInt32): UInt32 {
    var t = ti
    if (cjwTiKind(t) == CJW_KIND_TEMP_ENUM && cjwTiSuper(t) != 0u32) {
        t = cjwTiSuper(t)
    }
    let ed = findExtData(t, itf)
    if (ed == 0u32) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    tryUpdateExtData(t, itf, ed)
    return wasmReadU32(ed + CJW_ED_FUNCTABLE_OFFSET)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetMTable(ti: UInt32, itf: UInt32): UInt32 {
    unsafe { cjw_heap_lock() }
    let ft = getMTableLocked(ti, itf)
    unsafe { cjw_heap_unlock() }
    return ft
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func getMethodOuterTiLocked(ti: UInt32, itf: UInt32, index: UInt64): UInt32 {
    if (ti == itf) { return ti }
    if (cjwTiKind(ti) == CJW_KIND_TEMP_ENUM && cjwTiSuper(ti) != 0u32) {
        return getMethodOuterTiLocked(cjwTiSuper(ti), itf, index)
    }
    let ed = findExtData(ti, itf)
    if (ed == 0u32) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    tryUpdateExtData(ti, itf, ed)
    let ftSize = UInt64(wasmReadU16(ed + CJW_ED_FTSIZE_OFFSET))
    if (index >= ftSize) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_TYPEQUERY)
        return 0u32
    }
    let ft = wasmReadU32(ed + CJW_ED_FUNCTABLE_OFFSET)
    if ((wasmReadU8(ed + CJW_ED_FLAG_OFFSET) & 1u8) != 0u8) {
        var owner = ti
        if (!edTargetsType(ed, owner)) {
            var s = if (isClassLike(cjwTiKind(ti))) { cjwTiSuper(ti) } else { 0u32 }
            while (s != 0u32) {
                if (edTargetsType(ed, s) && edMatchesWhere(ed, s)) {
                    owner = s
                    break
                }
                s = if (isClassLike(cjwTiKind(s))) { cjwTiSuper(s) } else { 0u32 }
            }
        }
        let outerSlot = wasmReadU32(ft + (UInt32(ftSize) + UInt32(index)) * 4u32)
        if (outerSlot != 0u32) {
            if (wasmReadU8(owner + CJW_TI_TYPEARGNUM_OFFSET) == 0u8) {
                return outerSlot
            }
            let outerFn = CFunc<(UInt32) -> UInt32>(wasmMemPtr(outerSlot))
            return unsafe { outerFn(owner) }
        }
    }
    let fnPtr = wasmReadU32(ft + UInt32(index) * 4u32)
    var s = if (isClassLike(cjwTiKind(ti))) { cjwTiSuper(ti) } else { 0u32 }
    while (s != 0u32) {
        let sed = findExtData(s, itf)
        if (sed != 0u32) {
            tryUpdateExtData(s, itf, sed)
            let sFtSize = UInt64(wasmReadU16(sed + CJW_ED_FTSIZE_OFFSET))
            let sFt = wasmReadU32(sed + CJW_ED_FUNCTABLE_OFFSET)
            if (index < sFtSize && wasmReadU32(sFt + UInt32(index) * 4u32) == fnPtr) {
                return getMethodOuterTiLocked(s, itf, index)
            }
        }
        s = if (isClassLike(cjwTiKind(s))) { cjwTiSuper(s) } else { 0u32 }
    }
    return ti
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetMethodOuterTI(ti: UInt32, itf: UInt32, index: UInt64): UInt32 {
    unsafe { cjw_heap_lock() }
    let res = getMethodOuterTiLocked(ti, itf, index)
    unsafe { cjw_heap_unlock() }
    return res
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetMTableAndOuterTI(ti: UInt32, itf: UInt32, index: UInt64, outerTiOut: UInt32): UInt32 {
    unsafe { cjw_heap_lock() }
    let ft = getMTableLocked(ti, itf)
    let outer = getMethodOuterTiLocked(ti, itf, index)
    if (outerTiOut != 0u32) {
        wasmWriteU32(outerTiOut, outer)
    }
    unsafe { cjw_heap_unlock() }
    return ft
}

// ---- Tuple Type Check (CjWasmRuntime.c:883-935) ------------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isTupleTypeOfImpl(obj: UInt32, typeInfo: UInt32, targetTypeInfo: UInt32): UInt8 {
    if (cjwTiKind(targetTypeInfo) != CJW_KIND_TUPLE) { return 0u8 }
    var ti = typeInfo
    var base: UInt32 = 0u32
    if (ti == 0u32) {
        ti = cjwObjTi(obj)
        base = CJW_OBJECT_HEADER_SIZE
    }
    if (ti == 0u32 || cjwTiKind(ti) != CJW_KIND_TUPLE) { return 0u8 }
    if (sameType(ti, targetTypeInfo)) { return 1u8 }
    let fieldNum = wasmReadU16(ti + CJW_TI_FIELDNUM_OFFSET)
    if (fieldNum != wasmReadU16(targetTypeInfo + CJW_TI_FIELDNUM_OFFSET)) { return 0u8 }
    let tiFields = wasmReadU32(ti + CJW_TI_FIELDS_OFFSET)
    let tgtFields = wasmReadU32(targetTypeInfo + CJW_TI_FIELDS_OFFSET)
    let tiOffs = wasmReadU32(ti + CJW_TI_OFFSETS_OFFSET)
    if (fieldNum > 0u16 && (tiFields == 0u32 || tgtFields == 0u32 || tiOffs == 0u32)) {
        return 0u8
    }
    var idx: UInt32 = 0u32
    while (idx < UInt32(fieldNum)) {
        let fTi = wasmReadU32(tiFields + idx * 4u32)
        let fTgt = wasmReadU32(tgtFields + idx * 4u32)
        if (fTi == 0u32 || fTgt == 0u32) { return 0u8 }
        let offset = wasmReadU32(tiOffs + idx * 4u32) + base
        let fTgtKind = cjwTiKind(fTgt)
        let fTiKind = cjwTiKind(fTi)
        if (fTgtKind < 0i8) {
            if (!isClassLike(fTiKind) && fTiKind != CJW_KIND_TEMP_ENUM &&
                fTiKind != CJW_KIND_INTERFACE && fTiKind != CJW_KIND_FUNC) {
                return 0u8
            }
            let curObj = wasmReadU32(obj + offset)
            if (curObj == 0u32) { return 0u8 }
            if (isSubTypeLocked(cjwObjTi(curObj), fTgt) == 0u8) { return 0u8 }
        } else if (fTgtKind == CJW_KIND_TUPLE) {
            if (fTiKind != CJW_KIND_TUPLE) { return 0u8 }
            if (isTupleTypeOfImpl(obj + offset, fTi, fTgt) == 0u8) { return 0u8 }
        } else if (isSubTypeLocked(fTi, fTgt) == 0u8) {
            return 0u8
        }
        idx += 1u32
    }
    return 1u8
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_IsTupleTypeOf(obj: UInt32, typeInfo: UInt32, targetTypeInfo: UInt32): UInt8 {
    if (obj == 0u32 || targetTypeInfo == 0u32) { return 0u8 }
    unsafe { cjw_heap_lock() }
    let r = isTupleTypeOfImpl(obj, typeInfo, targetTypeInfo)
    unsafe { cjw_heap_unlock() }
    return r
}
