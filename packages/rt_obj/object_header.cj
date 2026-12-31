// Pure-Cangjie Object Header, StateWord, Array Header, GCTib & TypeInfo Prototype (`rt_obj`)
//
// Zero-Allocation Bootstrap Invariants (DESIGN.md I1, I2, I3):
//   - Every function and struct method carries `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @OverflowWrapping`.
//   - Zero `class` instances, zero `Array`/`ArrayList`, zero `String`, zero closures, zero interface
//     dispatch, zero managed `throw` paths, and zero `std.sync.Atomic*` heap wrappers.
//   - All atomic accesses operate directly on raw `CPointer<T>` slots via `@FastNative` leaf intrinsics.
//
// Verified Ground-Truth Source Anchors:
//   - `wt_007_rt_int/runtime/src/Common/BaseObject.h:102-125` (`sizeof(BaseObject) == 8`)
//   - `wt_007_rt_int/runtime/src/Common/StateWord.h:17-137` (`sizeof(StateWord) == 8`, 48b TypeInfo* + 16b ObjectState;
//     header forwarding/lock `stateCode` removed in commit `b3e2e096bf`, `zRelocate.cpp:369`)
//   - `wt_007_rt_int/runtime/src/ObjectModel/MArray.inline.h:25-31, 125-137` (`sizeof(MArray) == 16`, `length @ +8`)
//   - `wt_007_rt_int/runtime/src/ObjectModel/Flags.h:15-145` (`TypeKind`, `FLAG_*`, `MODIFIER_*`)
//   - `wt_007_rt_int/runtime/src/ObjectModel/MClass.h:716-909, 1149-1152, 1215-1239, 1316-1354` (`GCTib`, `TypeInfo`, L14 `IsSuperReady`)
//   - `wt_007_rt_int/runtime/src/ObjectModel/MClass.cpp:1612-1658, 2264-2309` (`IsSubType`, `TypeInfoLayoutCheck`, 96 B, align 8)
//   - `wt_007_rt_int/runtime/src/TypeInfoManager.cpp:1296-1316` (L14 `PublishSuperTypeInfo`, commit `1f43b3a0c2`)
//   - `wt_007_llvm_linkorder/llvm/include/llvm/CodeGen/CangjieRuntimeLayout.h:14-59`
//   - `wt_007_rt_int/runtime/src/wasm/{CjWasmRuntime.h:10-16, 52-57; CjWasmObjectModel.h:9-60; CjWasmRuntime.c:227-254}`
//     (Wasm32: 8-byte object header, 16-byte array header, 56-byte `CjwTI` TypeInfo, 4-byte GCTib slot stride)

package rt_obj

// =============================================================================
// 0. Bare-Metal Atomic & Raw Pointer Substrate (Zero Heap Allocation)
// =============================================================================

public const RT_ATOMIC_RELAXED: Int32 = 0
public const RT_ATOMIC_ACQUIRE: Int32 = 2
public const RT_ATOMIC_RELEASE: Int32 = 3
public const RT_ATOMIC_ACQ_REL: Int32 = 4
public const RT_ATOMIC_SEQ_CST: Int32 = 5

@FastNative
foreign func __atomic_load_2(ptr: CPointer<UInt16>, memorder: Int32): UInt16

@FastNative
foreign func __atomic_store_2(ptr: CPointer<UInt16>, val: UInt16, memorder: Int32): Unit

@FastNative
foreign func __atomic_fetch_or_2(ptr: CPointer<UInt16>, val: UInt16, memorder: Int32): UInt16

@FastNative
foreign func __atomic_fetch_and_2(ptr: CPointer<UInt16>, val: UInt16, memorder: Int32): UInt16

@FastNative
foreign func __atomic_load_4(ptr: CPointer<UInt32>, memorder: Int32): UInt32

@FastNative
foreign func __atomic_store_4(ptr: CPointer<UInt32>, val: UInt32, memorder: Int32): Unit

@FastNative
foreign func __atomic_load_8(ptr: CPointer<UInt64>, memorder: Int32): UInt64

@FastNative
foreign func __atomic_store_8(ptr: CPointer<UInt64>, val: UInt64, memorder: Int32): Unit

// Reconstructs a typed `CPointer<T>` from a raw `UIntNative` address without
// calling `CPointer.-` (whose std.core wrapper contains a throwing `Int64.Min` branch).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func ptrFromAddr<T>(addr: UIntNative): CPointer<T> where T <: CType {
    let base = CPointer<UInt8>()
    return CPointer<T>(base + Int64(addr))
}

// Branch-minimal trailing-zeros count for non-zero 64-bit words (returns 64 when `x == 0`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func ctzU64(x: UInt64): UInt32 {
    if (x == 0u64) {
        return 64u32
    }
    var v = x
    var n: UInt32 = 0u32
    if ((v & 0x0000_0000_FFFF_FFFFu64) == 0u64) {
        n += 32u32
        v >>= 32
    }
    if ((v & 0x0000_0000_0000_FFFFu64) == 0u64) {
        n += 16u32
        v >>= 16
    }
    if ((v & 0x0000_0000_0000_00FFu64) == 0u64) {
        n += 8u32
        v >>= 8
    }
    if ((v & 0x0000_0000_0000_000Fu64) == 0u64) {
        n += 4u32
        v >>= 4
    }
    if ((v & 0x0000_0000_0000_0003u64) == 0u64) {
        n += 2u32
        v >>= 2
    }
    if ((v & 0x0000_0000_0000_0001u64) == 0u64) {
        n += 1u32
    }
    return n
}

// =============================================================================
// 1. Object & Array Header ABI Constants (Unified Native 64-bit & Wasm32)
// =============================================================================
// Ground truth (`BaseObject.h:104,124`, `MArray.inline.h:27-29`,
// `CangjieRuntimeLayout.h:14-18`, `CjWasmRuntime.h:14-16`, `CjWasmObjectModel.h:9-10`):
//   - BOTH 64-bit Native (ZGC compact header) and 32-bit Wasm32 use an 8-byte
//     `BaseObject` header and a 16-byte `MArray` header (`i64 length` at `+8`).

public const OBJECT_STATE_WORD_OFFSET: UIntNative = 0
public const OBJECT_HEADER_SIZE: UIntNative = 8
public const ARRAY_LENGTH_OFFSET: UIntNative = 8
public const ARRAY_HEADER_SIZE: UIntNative = 16
public const LARGE_ARRAY_INIT_SEGMENT_SIZE: UIntNative = 65536
public const MAX_MANAGED_ARRAY_BYTES: UInt64 = 0x7FFF_FFFF_FFFF_FFF8u64

// =============================================================================
// 2. ObjectState & 64-bit Native StateWord (`Common/StateWord.h:17-137`)
// =============================================================================
// Note on ZGC Header Layout (`b3e2e096bf`, `zRelocate.cpp:369`):
//   Legacy 2-bit `ObjectStateCode` (`NORMAL=0, LOCKED=1, FORWARDING=2, FORWARDED=3`)
//   was removed from `StateWord`: ZGC tracks relocation forwarding exclusively off-heap
//   in `ZForwardingTable` (`Heap/z/zForwardingTable.hpp`).
//   `INVISIBLE_OBJECT_BIT` retains bit position 2 (`1u16 << 2 = 0x0004`) inside the
//   upper 16-bit `ObjectState` halfword (bit 50 of the 64-bit `StateWord`).

public const OBJECT_STATE_NORMAL: UInt16 = 0u16
public const OBJECT_STATE_INVISIBLE_BIT: UInt16 = 4u16 // 1u16 << 2 (`StateWord.h:20`)

public const STATE_WORD_ADDRESS_BIT_COUNT: UInt32 = 48u32
public const STATE_WORD_ADDRESS_ALIGN_MASK: UInt64 = 7u64 // `TypeInfo` MUST be 8-byte aligned (`MClass.cpp:2308`)
public const STATE_WORD_LOW32_MASK: UInt64 = 0x0000_0000_FFFF_FFFFu64
public const STATE_WORD_HIGH16_SHIFT: UInt64 = 32u64
public const STATE_WORD_HIGH16_MASK: UInt64 = 0x0000_0000_0000_FFFFu64
public const STATE_WORD_ADDR48_MASK: UInt64 = 0x0000_FFFF_FFFF_FFFFu64
public const STATE_WORD_STATE_SHIFT: UInt64 = 48u64
public const STATE_WORD_STATE_MASK: UInt64 = 0x0000_0000_0000_FFFFu64
public const STATE_WORD_OBJECT_STATE_BYTE_OFFSET: Int64 = 6 // Little-endian offset of `uint16_t stateBits`

@C
public struct ObjectState {
    public var stateBits: UInt16 = OBJECT_STATE_NORMAL

    public init(bits: UInt16) {
        this.stateBits = bits
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isInvisible(): Bool {
        return (stateBits & OBJECT_STATE_INVISIBLE_BIT) != 0u16
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func withInvisible(invisible: Bool): ObjectState {
        if (invisible) {
            return ObjectState(stateBits | OBJECT_STATE_INVISIBLE_BIT)
        }
        return ObjectState(stateBits & (!OBJECT_STATE_INVISIBLE_BIT))
    }
}

// 8-byte compact object header (`sizeof(StateWord) == 8`, `StateWord.h:137`).
// Little-endian physical layout matches C++ `StateWord`:
//   bytes [0..3]: `uint32_t typeInfoLow32`
//   bytes [4..5]: `uint16_t typeInfoHigh16`
//   bytes [6..7]: `ObjectState objectState` (`uint16_t stateBits`)
@C
public struct StateWord {
    public var rawBits: UInt64 = 0u64

    public init(bits: UInt64) {
        this.rawBits = bits
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static func isValidTypeInfoAddress(addr: UInt64): Bool {
        return addr != 0u64 &&
            (addr & (!STATE_WORD_ADDR48_MASK)) == 0u64 &&
            (addr & STATE_WORD_ADDRESS_ALIGN_MASK) == 0u64
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static func encodeWithState(typeInfoAddr: UInt64, stateBits: UInt16): StateWord {
        let addrPart = typeInfoAddr & STATE_WORD_ADDR48_MASK
        let statePart = (UInt64(stateBits) & STATE_WORD_STATE_MASK) << 48
        return StateWord(addrPart | statePart)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static func encode(typeInfoAddr: UInt64, invisible: Bool): StateWord {
        let bits: UInt16 = if (invisible) {
            OBJECT_STATE_NORMAL | OBJECT_STATE_INVISIBLE_BIT
        } else {
            OBJECT_STATE_NORMAL
        }
        return encodeWithState(typeInfoAddr, bits)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func typeInfoLow32(): UInt32 {
        return UInt32(rawBits & STATE_WORD_LOW32_MASK)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func typeInfoHigh16(): UInt16 {
        return UInt16((rawBits >> 32) & STATE_WORD_HIGH16_MASK)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func typeInfoAddr(): UInt64 {
        let low = UInt64(typeInfoLow32())
        let high = UInt64(typeInfoHigh16())
        return (high << 32) | low
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func stateBits(): UInt16 {
        return UInt16((rawBits >> 48) & STATE_WORD_STATE_MASK)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func objectState(): ObjectState {
        return ObjectState(stateBits())
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isInvisible(): Bool {
        return (stateBits() & OBJECT_STATE_INVISIBLE_BIT) != 0u16
    }

    // Matches `StateWord::IsValidStateWord` (`StateWord.h:98`) plus ZGC's 8-byte
    // `ADDRESS_ALIGN_MASK` requirement (`MClass.h:1088-1094`, `Mutator.cpp:597`).
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isValid(): Bool {
        let addr = typeInfoAddr()
        return addr != 0u64 && (addr & STATE_WORD_ADDRESS_ALIGN_MASK) == 0u64
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func withTypeInfoAddr(newTypeInfoAddr: UInt64): StateWord {
        return StateWord.encodeWithState(newTypeInfoAddr, stateBits())
    }
}

// Publishes `TypeInfo*` and `ObjectState` together with a single 64-bit release store,
// matching `StateWord::InitTypeInfoAndState` (`StateWord.h:81-96`) and `BaseObject::SetClassInfo`
// (`BaseObject.h:102-109`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func initObjectHeaderRelease(objAddr: UIntNative, typeInfoAddr: UInt64, invisible: Bool): Unit {
    let header = StateWord.encode(typeInfoAddr, invisible)
    let wordPtr = CPointer<UInt64>(CPointer<UInt8>() + Int64(objAddr))
    __atomic_store_8(wordPtr, header.rawBits, RT_ATOMIC_RELEASE)
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func loadStateWordAcquire(objAddr: UIntNative): StateWord {
    let wordPtr = CPointer<UInt64>(CPointer<UInt8>() + Int64(objAddr))
    return StateWord(__atomic_load_8(wordPtr, RT_ATOMIC_ACQUIRE))
}

// Atomic `ObjectState` halfword read/modify at `objAddr + 6` (`StateWord.h:26-41`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func isObjectInvisibleAcquire(objAddr: UIntNative): Bool {
    let statePtr = ptrFromAddr<UInt16>(objAddr + UIntNative(STATE_WORD_OBJECT_STATE_BYTE_OFFSET))
    let bits = __atomic_load_2(statePtr, RT_ATOMIC_ACQUIRE)
    return (bits & OBJECT_STATE_INVISIBLE_BIT) != 0u16
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func setObjectInvisibleRelease(objAddr: UIntNative, invisible: Bool): Unit {
    let statePtr = ptrFromAddr<UInt16>(objAddr + UIntNative(STATE_WORD_OBJECT_STATE_BYTE_OFFSET))
    if (invisible) {
        __atomic_fetch_or_2(statePtr, OBJECT_STATE_INVISIBLE_BIT, RT_ATOMIC_RELEASE)
    } else {
        __atomic_fetch_and_2(statePtr, !OBJECT_STATE_INVISIBLE_BIT, RT_ATOMIC_RELEASE)
    }
}

// =============================================================================
// 3. Wasm32 8-Byte Object Header & Universal 16-Byte Array Header
// =============================================================================

// Wasm32 ABI reserves an 8-byte aligned object header (`CjWasmRuntime.h:10-14`):
//   bytes [0..3]: 32-bit `TypeInfo*` (`cjw_obj_ti`, `CjWasmObjectModel.h:49`)
//   bytes [4..7]: 32-bit reserved/aux header word (keeps payload & array length 8B-aligned)
@C
public struct WasmObjectHeader {
    public var typeInfoAddr32: UInt32 = 0u32
    public var reserved32: UInt32 = 0u32

    public init(tiAddr32: UInt32, aux32: UInt32) {
        this.typeInfoAddr32 = tiAddr32
        this.reserved32 = aux32
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isValid(): Bool {
        return typeInfoAddr32 != 0u32 && (typeInfoAddr32 & 3u32) == 0u32
    }
}

// Both 64-bit Native `MArray` (`MArray.inline.h:25-30`) and Wasm32 arrays
// (`CjWasmObjectModel.h:9-10`) place `Int64 length` at `+8` for a 16-byte header.
@C
public struct ArrayHeader {
    public var headerWord: UInt64 = 0u64
    public var length: Int64 = 0

    public init(word: UInt64, len: Int64) {
        this.headerWord = word
        this.length = len
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func nativeStateWord(): StateWord {
        return StateWord(headerWord)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static func contentOffset(): UIntNative {
        return ARRAY_HEADER_SIZE
    }
}

// Overflow-safe byte size of an array (`MArray.inline.h:125-137`).
// Returns `maxArrayBytes` sentinel on negative length or multiplication overflow.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func calculateArrayByteSize(nElems: Int64, elemBytes: UInt32, maxArrayBytes: UInt64): UInt64 {
    if (nElems < 0) {
        return maxArrayBytes
    }
    let headerBytes = UInt64(ARRAY_HEADER_SIZE)
    if (maxArrayBytes <= headerBytes) {
        return maxArrayBytes
    }
    if (elemBytes == 0u32) {
        return headerBytes
    }
    let eb = UInt64(elemBytes)
    let count = UInt64(nElems)
    let maxLength = (maxArrayBytes - headerBytes) / eb
    if (count >= maxLength) {
        return maxArrayBytes
    }
    return count * eb + headerBytes
}

// =============================================================================
// 4. TypeKind & TypeInfo Flags (`ObjectModel/Flags.h:15-145`)
// =============================================================================

// Reference types (all negative `Int8`; `kind < 0` <=> reference type).
public const TYPE_KIND_CLASS: Int8 = -128
public const TYPE_KIND_INTERFACE: Int8 = -127
public const TYPE_KIND_RAWARRAY: Int8 = -126
public const TYPE_KIND_FUNC: Int8 = -125
public const TYPE_KIND_TEMP_ENUM: Int8 = -124
public const TYPE_KIND_WEAKREF_CLASS: Int8 = -123
public const TYPE_KIND_FOREIGN_PROXY: Int8 = -122
public const TYPE_KIND_EXPORTED_REF: Int8 = -121
public const TYPE_KIND_FINALREF_CLASS: Int8 = -120
public const TYPE_KIND_GENERIC_CUSTOM: Int8 = -2
public const TYPE_KIND_GENERIC_TI: Int8 = -1

// Value types (`kind >= 0`).
public const TYPE_KIND_NOTHING: Int8 = 0
public const TYPE_KIND_UNIT: Int8 = 1
public const TYPE_KIND_BOOL: Int8 = 2
public const TYPE_KIND_RUNE: Int8 = 3
public const TYPE_KIND_UINT8: Int8 = 4
public const TYPE_KIND_UINT16: Int8 = 5
public const TYPE_KIND_UINT32: Int8 = 6
public const TYPE_KIND_UINT64: Int8 = 7
public const TYPE_KIND_UINT_NATIVE: Int8 = 8
public const TYPE_KIND_INT8: Int8 = 9
public const TYPE_KIND_INT16: Int8 = 10
public const TYPE_KIND_INT32: Int8 = 11
public const TYPE_KIND_INT64: Int8 = 12
public const TYPE_KIND_INT_NATIVE: Int8 = 13
public const TYPE_KIND_FLOAT16: Int8 = 14
public const TYPE_KIND_FLOAT32: Int8 = 15
public const TYPE_KIND_FLOAT64: Int8 = 16
public const TYPE_KIND_CSTRING: Int8 = 17
public const TYPE_KIND_CPOINTER: Int8 = 18
public const TYPE_KIND_CFUNC: Int8 = 19
public const TYPE_KIND_VARRAY: Int8 = 20
public const TYPE_KIND_TUPLE: Int8 = 21
public const TYPE_KIND_STRUCT: Int8 = 22
public const TYPE_KIND_ENUM: Int8 = 23
public const TYPE_KIND_MAX: Int8 = 24

// `TypeInfo.flag` bitmasks (`Flags.h:58-65`).
public const TYPE_FLAG_HAS_REF_FIELD: UInt8 = 0x01u8
public const TYPE_FLAG_HAS_FINALIZER: UInt8 = 0x02u8
public const TYPE_FLAG_FUTURE_CLASS: UInt8 = 0x04u8
public const TYPE_FLAG_MUTEX_CLASS: UInt8 = 0x08u8
public const TYPE_FLAG_MONITOR_CLASS: UInt8 = 0x10u8
public const TYPE_FLAG_WAIT_QUEUE_CLASS: UInt8 = 0x20u8
public const TYPE_FLAG_REFLECTION: UInt8 = 0x40u8
public const TYPE_FLAG_HAS_EXT_PART: UInt8 = 0x80u8

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func isRefTypeKind(kind: Int8): Bool {
    return kind < 0i8
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func isStructLikeTypeKind(kind: Int8): Bool {
    return kind == TYPE_KIND_STRUCT || kind == TYPE_KIND_TUPLE || kind == TYPE_KIND_ENUM
}

// Free StateWord decode (`StateWord.h:57-66`): low32 | high16 << 32. Bits 48..63 are ObjectState.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func stateWordBitsTypeInfoAddr(bits: UInt64): UInt64 {
    return bits & STATE_WORD_ADDR48_MASK
}

// Free TypeKind predicates: callable across packages without a TypeInfoRaw value
// (struct methods carry a hidden `this` TypeInfo argument that --freestanding does not emit).

// `MClass.inline.h:128-134 (v0.0.8 adds EXPORTED_REF / FOREIGN_PROXY)`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsClass(kind: Int8): Bool {
    return kind == TYPE_KIND_CLASS ||
        kind == TYPE_KIND_TEMP_ENUM ||
        kind == TYPE_KIND_WEAKREF_CLASS ||
        kind == TYPE_KIND_FINALREF_CLASS ||
        kind == TYPE_KIND_EXPORTED_REF ||
        kind == TYPE_KIND_FOREIGN_PROXY
}

// `MClass.inline.h:126`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsInterface(kind: Int8): Bool {
    return kind == TYPE_KIND_INTERFACE
}

// `MClass.inline.h:158`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsStruct(kind: Int8): Bool {
    return kind == TYPE_KIND_STRUCT
}

// `MClass.inline.h:148`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsTuple(kind: Int8): Bool {
    return kind == TYPE_KIND_TUPLE
}

// `MClass.inline.h:150`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsEnum(kind: Int8): Bool {
    return kind == TYPE_KIND_ENUM
}

// `MClass.inline.h:152`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsTempEnum(kind: Int8): Bool {
    return kind == TYPE_KIND_TEMP_ENUM
}

// `MClass.inline.h:163`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsFunc(kind: Int8): Bool {
    return kind == TYPE_KIND_FUNC
}

// `MClass.inline.h:197-200`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsGeneric(kind: Int8): Bool {
    return kind == TYPE_KIND_GENERIC_TI || kind == TYPE_KIND_GENERIC_CUSTOM
}

// `MClass.inline.h:214-217`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsPrimitiveType(kind: Int8): Bool {
    return kind <= TYPE_KIND_CFUNC && kind >= TYPE_KIND_NOTHING
}

// `MClass.inline.h:202-205`
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func typeKindIsReflectUnsupportedType(kind: Int8): Bool {
    return kind == TYPE_KIND_VARRAY
}

// =============================================================================
// 5. GCTib Descriptor & Zero-Allocation GCTibSlotStream (`MClass.h:716-909`)
// =============================================================================
// 64-bit `GCTib` union (`MClass.h:846-859`):
//   - Bit 63 == 1 (`GCTIB_INLINE_SIGN_BIT`): inline 63-bit `ShortGCTib` bitmap;
//     bit `k` (`0..62`) marks reference slot at `contentAddr + k * 8`.
//   - Bit 63 == 0: pointer to `StdGCTib { u32 nBitmapWords; u8 bitmapWords[]; }`;
//     bit `b` (`0..7`) of `bitmapWords[i]` marks slot at `contentAddr + (i * 8 + b) * slotBytes`
//     (`slotBytes = 8` on 64-bit native; `slotBytes = 4` on Wasm32 per `CjWasmObjectModel.h:38-47`).

public const GCTIB_INLINE_SIGN_BIT: UInt64 = 0x8000_0000_0000_0000u64

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func isInlineGCTibWord(gctibWord: UInt64): Bool {
    return (gctibWord & GCTIB_INLINE_SIGN_BIT) != 0u64
}

// Zero-allocation value-type cursor over reference field addresses described by a `GCTib`.
// Eliminates closure/virtual dispatch overhead on GC mark and struct-copy paths.
public struct GCTibSlotStream {
    public var contentAddr: UIntNative = 0
    public var slotBytes: UIntNative = 8
    public var inlineBits: UInt64 = 0u64
    public var bitmapBytes: CPointer<UInt8> = CPointer<UInt8>()
    public var totalBytes: UInt32 = 0u32
    public var byteIdx: UInt32 = 0u32
    public var curByteBits: UInt32 = 0u32
    public var isInline: Bool = true

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func fromNativeGCTib(gctibWord: UInt64, contentAddr: UIntNative): GCTibSlotStream {
        var s = GCTibSlotStream()
        s.contentAddr = contentAddr
        s.slotBytes = 8
        if (isInlineGCTibWord(gctibWord)) {
            s.isInline = true
            s.inlineBits = gctibWord & (!GCTIB_INLINE_SIGN_BIT)
            return s
        }
        s.isInline = false
        if (gctibWord == 0u64) {
            return s
        }
        let headerPtr = ptrFromAddr<UInt32>(UIntNative(gctibWord))
        let nWords = headerPtr.read(0)
        s.totalBytes = nWords
        s.bitmapBytes = ptrFromAddr<UInt8>(UIntNative(gctibWord) + 4)
        s.byteIdx = 0u32
        if (nWords > 0u32) {
            s.curByteBits = UInt32(s.bitmapBytes.read(0))
        }
        return s
    }

    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public static unsafe func fromStdGCTibPtr(
        stdGctibAddr: UIntNative,
        contentAddr: UIntNative,
        slotBytes: UIntNative
    ): GCTibSlotStream {
        var s = GCTibSlotStream()
        s.contentAddr = contentAddr
        s.slotBytes = slotBytes
        s.isInline = false
        if (stdGctibAddr == 0) {
            return s
        }
        let nWords = ptrFromAddr<UInt32>(stdGctibAddr).read(0)
        s.totalBytes = nWords
        s.bitmapBytes = ptrFromAddr<UInt8>(stdGctibAddr + 4)
        s.byteIdx = 0u32
        if (nWords > 0u32) {
            s.curByteBits = UInt32(s.bitmapBytes.read(0))
        }
        return s
    }

    // Yields the next reference slot address, or `0` when all marked slots have been visited.
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public mut unsafe func nextSlotAddr(): UIntNative {
        if (isInline) {
            if (inlineBits == 0u64) {
                return 0
            }
            let bitIdx = ctzU64(inlineBits)
            inlineBits = inlineBits & (inlineBits - 1u64)
            return contentAddr + UIntNative(bitIdx) * slotBytes
        }
        while (byteIdx < totalBytes) {
            if (curByteBits != 0u32) {
                let bitIdx = ctzU64(UInt64(curByteBits))
                curByteBits = curByteBits & (curByteBits - 1u32)
                let slotIndex = UIntNative(byteIdx) * 8 + UIntNative(bitIdx)
                return contentAddr + slotIndex * slotBytes
            }
            byteIdx += 1u32
            if (byteIdx < totalBytes) {
                curByteBits = UInt32(bitmapBytes.read(Int64(byteIdx)))
            }
        }
        return 0
    }
}

// =============================================================================
// 6. TypeInfo Binary ABI Layouts & L14 `IsSuperReady` Publication Protocol
// =============================================================================

// 64-bit Native `TypeInfo` byte offsets (`CangjieRuntimeLayout.h:19-59`, `MClass.cpp:2268-2288`).
public const TI64_NAME_OFFSET: UIntNative = 0
public const TI64_TYPE_OFFSET: UIntNative = 8
public const TI64_FLAG_OFFSET: UIntNative = 9
public const TI64_FIELD_NUM_OFFSET: UIntNative = 10
public const TI64_INSTANCE_SIZE_OFFSET: UIntNative = 12
public const TI64_GCTIB_OFFSET: UIntNative = 16
public const TI64_UUID_OFFSET: UIntNative = 24
public const TI64_ALIGN_OFFSET: UIntNative = 28
public const TI64_TYPE_ARGS_NUM_OFFSET: UIntNative = 29
public const TI64_VALID_INHERIT_NUM_OFFSET: UIntNative = 30
public const TI64_FIELD_OFFSETS_OFFSET: UIntNative = 32
public const TI64_SOURCE_GENERIC_OFFSET: UIntNative = 40
public const TI64_TYPE_ARGS_OFFSET: UIntNative = 48
public const TI64_FIELDS_OFFSET: UIntNative = 56
public const TI64_SUPER_OFFSET: UIntNative = 64
public const TI64_VEXTENSION_START_OFFSET: UIntNative = 72
public const TI64_MTABLE_DESC_OFFSET: UIntNative = 80
public const TI64_REFLECT_INFO_OFFSET: UIntNative = 88
public const TI64_TOTAL_SIZE: UIntNative = 96
public const TI64_REQUIRED_ALIGN: UIntNative = 8

// 32-bit Wasm32 `CjwTI` byte offsets (`CjWasmRuntime.h:52-57`, `CjWasmObjectModel.h:12-22`, `CjWasmRuntime.c:227-251`).
public const TI32_NAME_OFFSET: UIntNative = 0
public const TI32_TYPE_OFFSET: UIntNative = 4
public const TI32_FLAG_OFFSET: UIntNative = 5
public const TI32_FIELD_NUM_OFFSET: UIntNative = 6
public const TI32_INSTANCE_SIZE_OFFSET: UIntNative = 8
public const TI32_GCTIB_OFFSET: UIntNative = 12
public const TI32_UUID_OFFSET: UIntNative = 16
public const TI32_ALIGN_OFFSET: UIntNative = 20
public const TI32_TYPE_ARGS_NUM_OFFSET: UIntNative = 21
public const TI32_VALID_INHERIT_NUM_OFFSET: UIntNative = 22
public const TI32_FIELD_OFFSETS_OFFSET: UIntNative = 24
public const TI32_SOURCE_GENERIC_OFFSET: UIntNative = 28
public const TI32_TYPE_ARGS_OFFSET: UIntNative = 32
public const TI32_FIELDS_OFFSET: UIntNative = 36
public const TI32_SUPER_OFFSET: UIntNative = 40
public const TI32_VEXTENSION_START_OFFSET: UIntNative = 44
public const TI32_MTABLE_DESC_OFFSET: UIntNative = 48
public const TI32_REFLECT_INFO_OFFSET: UIntNative = 52
public const TI32_TOTAL_SIZE: UIntNative = 56

public const TI_INVALID_INHERIT_NUM: UInt16 = 0x7FFFu16
public const TI_MTABLE_UNINIT_TAG_BIT: UInt16 = 0x8000u16

// Exact 96-byte, 8-byte-aligned 64-bit `TypeInfo` binary mirror (`MClass.h:1316-1354`).
@C
public struct TypeInfoRaw {
    public var typeInfoName: CPointer<UInt8> = CPointer<UInt8>()       // +0
    public var typeKind: Int8 = TYPE_KIND_NOTHING                      // +8
    public var flag: UInt8 = 0u8                                       // +9
    public var fieldNum: UInt16 = 0u16                                 // +10
    public var instanceOrComponentSize: UInt32 = 0u32                  // +12 (union { instanceSize, componentSize })
    public var gctib: UInt64 = 0u64                                    // +16 (union GCTib)
    public var uuid: UInt32 = 0u32                                     // +24 (L14 acquire/release publication word!)
    public var align: UInt8 = 0u8                                      // +28
    public var typeArgsNum: UInt8 = 0u8                                // +29
    public var validInheritNum: UInt16 = TI_INVALID_INHERIT_NUM        // +30
    public var fieldOffsets: CPointer<UInt32> = CPointer<UInt32>()     // +32
    public var sourceGenericOrFinalizer: UInt64 = 0u64                 // +40 (union { sourceGeneric, finalizerMethod })
    public var typeArgs: CPointer<CPointer<TypeInfoRaw>> = CPointer<CPointer<TypeInfoRaw>>() // +48
    public var fields: CPointer<CPointer<TypeInfoRaw>> = CPointer<CPointer<TypeInfoRaw>>()   // +56
    public var superOrComponent: CPointer<TypeInfoRaw> = CPointer<TypeInfoRaw>()             // +64
    public var vExtensionDataStart: CPointer<CPointer<Unit>> = CPointer<CPointer<Unit>>()    // +72
    public var mTableDesc: UInt64 = 0u64                               // +80
    public var reflectOrEnumInfo: CPointer<Unit> = CPointer<Unit>()    // +88

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isRef(): Bool {
        return isRefTypeKind(typeKind)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isClass(): Bool {
        return typeKindIsClass(typeKind)
    }

    // `MClass.inline.h:126`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isInterface(): Bool {
        return typeKindIsInterface(typeKind)
    }

    // `MClass.inline.h:158`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isStruct(): Bool {
        return typeKindIsStruct(typeKind)
    }

    // `MClass.inline.h:148`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isTuple(): Bool {
        return typeKindIsTuple(typeKind)
    }

    // `MClass.inline.h:150`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isEnum(): Bool {
        return typeKindIsEnum(typeKind)
    }

    // `MClass.inline.h:152`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isTempEnum(): Bool {
        return typeKindIsTempEnum(typeKind)
    }

    // `MClass.inline.h:163`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isFunc(): Bool {
        return typeKindIsFunc(typeKind)
    }

    // `MClass.inline.h:197-200`: generic instantiation descriptors and custom generics.
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isGeneric(): Bool {
        return typeKindIsGeneric(typeKind)
    }

    // `MClass.inline.h:214-217`: NOTHING..CFUNC inclusive.
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isPrimitiveType(): Bool {
        return typeKindIsPrimitiveType(typeKind)
    }

    // `MClass.inline.h:202-205`
    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isReflectUnsupportedType(): Bool {
        return typeKindIsReflectUnsupportedType(typeKind)
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isRawArray(): Bool {
        return typeKind == TYPE_KIND_RAWARRAY
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func isWeakRefType(): Bool {
        return typeKind == TYPE_KIND_WEAKREF_CLASS
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func hasRefField(): Bool {
        return (flag & TYPE_FLAG_HAS_REF_FIELD) != 0u8
    }

    @Frozen
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @OverflowWrapping
    public func hasFinalizer(): Bool {
        return (flag & TYPE_FLAG_HAS_FINALIZER) != 0u8
    }
}

// Exact 56-byte Wasm32 `CjwTI` layout mirror (`CjWasmRuntime.c:227-251`),
// usable on both 32-bit targets and 64-bit cross-tooling/verifiers.
@C
public struct Wasm32TypeInfoRaw {
    public var namePtr32: UInt32 = 0u32               // +0
    public var typeKind: Int8 = TYPE_KIND_NOTHING     // +4
    public var flag: UInt8 = 0u8                      // +5
    public var fieldNum: UInt16 = 0u16                // +6
    public var instanceOrComponentSize: UInt32 = 0u32 // +8
    public var gctibPtr32: UInt32 = 0u32              // +12
    public var uuid: UInt32 = 0u32                    // +16
    public var align: UInt8 = 0u8                     // +20
    public var typeArgsNum: UInt8 = 0u8               // +21
    public var validInheritNum: UInt16 = 0u16         // +22
    public var fieldOffsetsPtr32: UInt32 = 0u32       // +24
    public var sourceGenericPtr32: UInt32 = 0u32      // +28
    public var typeArgsPtr32: UInt32 = 0u32           // +32
    public var fieldsPtr32: UInt32 = 0u32             // +36
    public var superOrComponentPtr32: UInt32 = 0u32   // +40
    public var extensionDefPtr32: UInt32 = 0u32       // +44
    public var mTablePtr32: UInt32 = 0u32             // +48
    public var reflectInfoPtr32: UInt32 = 0u32        // +52
}

// -----------------------------------------------------------------------------
// L14 Per-TypeInfo `IsSuperReady` Acquire/Release Protocol
// (`MClass.h:283-286, 1149-1152, 1215-1222`, `MClass.cpp:1624-1657`,
//  `TypeInfoManager.cpp:1296-1316`, commit `1f43b3a0c2`;
//  HotSpot `klass.cpp:492-500`, `klass.inline.hpp:121-131`)
// -----------------------------------------------------------------------------
// Generic `TypeInfo` instantiation fills `fieldOffsets`, `gctib`, `superTypeInfo`,
// and `mTableDesc` FIRST, and release-stores a non-zero `uuid` LAST.
// Concurrent readers acquire `uuid` (`typeInfoIsSuperReady`) before reading
// `superTypeInfo`, eliminating global `TypeInfoLookupCache` epoch flushes on
// generic instantiation!

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoGetUuidAcquire(ti: CPointer<TypeInfoRaw>): UInt32 {
    if (ti.isNull()) {
        return 0u32
    }
    let uuidPtr = ptrFromAddr<UInt32>(ti.toUIntNative() + TI64_UUID_OFFSET)
    return __atomic_load_4(uuidPtr, RT_ATOMIC_ACQUIRE)
}

// `TypeInfo::IsSuperReady()` (`MClass.h:1152`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoIsSuperReady(ti: CPointer<TypeInfoRaw>): Bool {
    return typeInfoGetUuidAcquire(ti) != 0u32
}

// `TypeInfoManager::PublishSuperTypeInfo` (`TypeInfoManager.cpp:1296-1306`).
// Enforces the L14 invariant `!ti->IsSuperReady()` before writing `superTypeInfo`:
// once `uuid` is published, `superTypeInfo` is immutable so cached subtype answers
// never go stale. Returns `false` (fail-closed) if `ti` is null or already published.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoPublishSuperBeforeUuid(
    ti: CPointer<TypeInfoRaw>,
    superTi: CPointer<TypeInfoRaw>
): Bool {
    if (ti.isNull() || typeInfoIsSuperReady(ti)) {
        return false
    }
    let superSlotPtr = ptrFromAddr<UInt64>(ti.toUIntNative() + TI64_SUPER_OFFSET)
    __atomic_store_8(superSlotPtr, UInt64(superTi.toUIntNative()), RT_ATOMIC_RELEASE)
    return true
}

// `TypeInfo::SetUUID` (`MClass.h:1215-1217`): final publication barrier of a newly
// constructed `TypeInfo`. Returns `false` if `ti` is null, `uuid == 0`, or already published.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoPublishUuidRelease(ti: CPointer<TypeInfoRaw>, uuid: UInt32): Bool {
    if (ti.isNull() || uuid == 0u32 || typeInfoIsSuperReady(ti)) {
        return false
    }
    let uuidPtr = ptrFromAddr<UInt32>(ti.toUIntNative() + TI64_UUID_OFFSET)
    __atomic_store_4(uuidPtr, uuid, RT_ATOMIC_RELEASE)
    return true
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoGetSuperAcquire(ti: CPointer<TypeInfoRaw>): CPointer<TypeInfoRaw> {
    if (ti.isNull()) {
        return CPointer<TypeInfoRaw>()
    }
    let superSlotPtr = ptrFromAddr<UInt64>(ti.toUIntNative() + TI64_SUPER_OFFSET)
    let raw = __atomic_load_8(superSlotPtr, RT_ATOMIC_ACQUIRE)
    return ptrFromAddr<TypeInfoRaw>(UIntNative(raw))
}

// Fast lock-free class hierarchy subtype walk (`MClass.cpp:1612-1658`, HotSpot `klass.inline.hpp:121-131`).
// Reads `targetUuid` once and acquires `uuid` (`IsSuperReady`) at each superclass hop
// before dereferencing its `superTypeInfo`. Also falls back to pointer identity and
// NUL-terminated `typeInfoName` comparison when an un-registered `static_gi` carries `uuid == 0`.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoNameEquals(a: CPointer<UInt8>, b: CPointer<UInt8>): Bool {
    if (a.toUIntNative() == b.toUIntNative()) {
        return !a.isNull()
    }
    if (a.isNull() || b.isNull()) {
        return false
    }
    var i: Int64 = 0
    while (true) {
        let ca = a.read(i)
        let cb = b.read(i)
        if (ca != cb) {
            return false
        }
        if (ca == 0u8) {
            return true
        }
        i += 1
    }
    return false
}

@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoIsClassSubTypeFast(
    sub: CPointer<TypeInfoRaw>,
    target: CPointer<TypeInfoRaw>
): Bool {
    if (sub.isNull() || target.isNull()) {
        return false
    }
    if (sub.toUIntNative() == target.toUIntNative()) {
        return true
    }
    let subVal = sub.read(0)
    if (subVal.typeKind == TYPE_KIND_NOTHING) {
        return true
    }
    let targetUuid = typeInfoGetUuidAcquire(target)
    if (targetUuid == 0u32) {
        return false
    }
    let subUuid = typeInfoGetUuidAcquire(sub)
    if (subUuid == 0u32) {
        return false
    }
    if (subUuid == targetUuid) {
        return true
    }
    let targetVal = target.read(0)
    if (!subVal.isClass() || !targetVal.isClass()) {
        return false
    }
    var curSuper = typeInfoGetSuperAcquire(sub)
    // Closure wrapper classes store a `TYPE_KIND_FUNC` TypeInfo in `super` (`MClass.cpp:1641-1645`).
    if (!curSuper.isNull() && curSuper.read(0).typeKind == TYPE_KIND_FUNC) {
        return false
    }
    while (!curSuper.isNull()) {
        let curUuid = typeInfoGetUuidAcquire(curSuper)
        if (curUuid == 0u32) {
            return false
        }
        if (curUuid == targetUuid) {
            return true
        }
        curSuper = typeInfoGetSuperAcquire(curSuper)
    }
    return false
}

// Exception-handler class subtype matcher (`EhTable.cpp:206`, `MClass.cpp:1609-1655`).
// Unlike concurrent generic construction where `typeInfoIsClassSubTypeFast` must gate
// on `IsSuperReady` (`uuid != 0`), an active thrown exception object and a compiled LSDA
// `@TType` catch target are already completely constructed immutable class `TypeInfo`s
// (including pre-baked `static_gi` generic exception classes whose `uuid` may still be `0`
// before lazy `TypeInfoManager` registration). Matches by pointer identity, `uuid` equality
// when both `uuid != 0`, or NUL-terminated `typeInfoName` equality when either `uuid == 0`.
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public unsafe func typeInfoIsClassSubTypeEh(
    sub: CPointer<TypeInfoRaw>,
    target: CPointer<TypeInfoRaw>
): Bool {
    if (sub.isNull() || target.isNull()) {
        return false
    }
    if (sub.toUIntNative() == target.toUIntNative()) {
        return true
    }
    let subVal = sub.read(0)
    if (subVal.typeKind == TYPE_KIND_NOTHING) {
        return true
    }
    let targetUuid = typeInfoGetUuidAcquire(target)
    let subUuid = typeInfoGetUuidAcquire(sub)
    if (targetUuid != 0u32 && subUuid != 0u32 && subUuid == targetUuid) {
        return true
    }
    let targetVal = target.read(0)
    if ((targetUuid == 0u32 || subUuid == 0u32) &&
        typeInfoNameEquals(subVal.typeInfoName, targetVal.typeInfoName)) {
        return true
    }
    if (!subVal.isClass() || !targetVal.isClass()) {
        return false
    }
    var curSuper = typeInfoGetSuperAcquire(sub)
    if (!curSuper.isNull() && curSuper.read(0).typeKind == TYPE_KIND_FUNC) {
        return false
    }
    while (!curSuper.isNull()) {
        if (curSuper.toUIntNative() == target.toUIntNative()) {
            return true
        }
        let curUuid = typeInfoGetUuidAcquire(curSuper)
        if (targetUuid != 0u32 && curUuid != 0u32) {
            if (curUuid == targetUuid) {
                return true
            }
        } else if (typeInfoNameEquals(curSuper.read(0).typeInfoName, targetVal.typeInfoName)) {
            return true
        }
        curSuper = typeInfoGetSuperAcquire(curSuper)
    }
    return false
}

// =============================================================================
// 7. Canonical Pure-Cangjie ABI Entrypoints (Zero `@C`, Direct Native-CC)
// =============================================================================
// Exported directly from `libcangjie-runtime.{so,a}` and `rt_obj.cjo` when
// `CJCJ_SELFHOST_RUNTIME=ON`. Both `cjc` CodeGen (via mangled `_CN6rt_obj*`
// symbols) and `stdlib` (`import rt_obj.*` with `@Frozen` cross-package
// inlining) call these with zero FFI / `@C` wrapper / saferegion overhead.
//
// C++ anchors: `CompilerCalls.cpp:475-482, 1805-1880`, `MClass.inline.h:84-274`,
// `StateWord.h:57-66`.

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetObjClass(obj: CPointer<Unit>): CPointer<Unit> {
    let addr = stateWordBitsTypeInfoAddr(unsafe { CPointer<UInt64>(obj).read() })
    return CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(addr) })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetTypeForAny(obj: CPointer<Unit>): CPointer<Unit> {
    let addr = stateWordBitsTypeInfoAddr(unsafe { CPointer<UInt64>(obj).read() })
    return CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(addr) })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetTypeName(ti: CPointer<Unit>): CPointer<UInt8> {
    return unsafe { CPointer<CPointer<UInt8>>(CPointer<UInt8>(ti) + Int64(TI64_NAME_OFFSET)).read() }
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsInterface(ti: CPointer<Unit>): Bool {
    return typeKindIsInterface(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsClass(ti: CPointer<Unit>): Bool {
    return typeKindIsClass(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsStruct(ti: CPointer<Unit>): Bool {
    return typeKindIsStruct(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsPrimitive(ti: CPointer<Unit>): Bool {
    return typeKindIsPrimitiveType(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsGeneric(ti: CPointer<Unit>): Bool {
    return typeKindIsGeneric(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsEnum(ti: CPointer<Unit>): Bool {
    let k = unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() }
    return typeKindIsEnum(k) || typeKindIsTempEnum(k)
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsFunction(ti: CPointer<Unit>): Bool {
    if (typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })) {
        return true
    }
    let sup = unsafe { CPointer<CPointer<Unit>>(CPointer<UInt8>(ti) + Int64(TI64_SUPER_OFFSET)).read() }
    if (sup.isNull()) {
        return false
    }
    return typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(sup) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsTuple(ti: CPointer<Unit>): Bool {
    return typeKindIsTuple(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsReflectUnsupportedType(ti: CPointer<Unit>): Bool {
    return typeKindIsReflectUnsupportedType(unsafe { CPointer<Int8>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_OFFSET)).read() })
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetTypeArgs(ti: CPointer<Unit>): CPointer<Unit> {
    return unsafe { CPointer<CPointer<Unit>>(CPointer<UInt8>(ti) + Int64(TI64_TYPE_ARGS_OFFSET)).read() }
}

@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetSuperTypeInfo(ti: CPointer<Unit>): CPointer<Unit> {
    return unsafe { CPointer<CPointer<Unit>>(CPointer<UInt8>(ti) + Int64(TI64_SUPER_OFFSET)).read() }
}

// `CompilerCalls.cpp:485-497` (`MCC_IsWrapperClassForAutoEnv`): checks whether
// `ti->GetName()` contains `":$Cw$"` at the first `':'` separator without libc `strchr`/`strncmp`.
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjIsWrapperClassForAutoEnv(ti: CPointer<Unit>): Bool {
    if (ti.isNull()) {
        return false
    }
    let name = rtObjGetTypeName(ti)
    if (name.isNull()) {
        return false
    }
    var i: Int64 = 0
    while (true) {
        let b = unsafe { name.read(i) }
        if (b == 0u8) {
            return false
        }
        if (b == 58u8) { // ':'
            return unsafe {
                name.read(i + 1) == 36u8 &&  // '$'
                name.read(i + 2) == 67u8 &&  // 'C'
                name.read(i + 3) == 119u8 && // 'w'
                name.read(i + 4) == 36u8     // '$'
            }
        }
        i += 1
    }
    return false
}

// `CompilerCalls.cpp:1881-1899` (`MCC_GetNumOfFunctionSignatureTypes`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetNumOfFunctionSignatureTypes(funcTi: CPointer<Unit>): UInt32 {
    if (funcTi.isNull()) {
        return 0u32
    }
    var ti = CPointer<Unit>()
    if (typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(funcTi) + Int64(TI64_TYPE_OFFSET)).read() })) {
        ti = funcTi
    } else {
        let sup = rtObjGetSuperTypeInfo(funcTi)
        if (!sup.isNull() && typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(sup) + Int64(TI64_TYPE_OFFSET)).read() })) {
            ti = sup
        } else {
            return 0u32
        }
    }
    let argsPtr = CPointer<CPointer<Unit>>(rtObjGetTypeArgs(ti))
    if (argsPtr.isNull()) {
        return 0u32
    }
    let funcType = unsafe { argsPtr.read(0) }
    if (funcType.isNull()) {
        return 0u32
    }
    return UInt32(unsafe { (CPointer<UInt8>(funcType) + Int64(TI64_TYPE_ARGS_NUM_OFFSET)).read(0) })
}

// `CompilerCalls.cpp:1901-1919` (`MCC_GetFunctionSignatureTypes`).
@Frozen
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@OverflowWrapping
public func rtObjGetFunctionSignatureTypes(funcTi: CPointer<Unit>): CPointer<Unit> {
    if (funcTi.isNull()) {
        return CPointer<Unit>()
    }
    var ti = CPointer<Unit>()
    if (typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(funcTi) + Int64(TI64_TYPE_OFFSET)).read() })) {
        ti = funcTi
    } else {
        let sup = rtObjGetSuperTypeInfo(funcTi)
        if (!sup.isNull() && typeKindIsFunc(unsafe { CPointer<Int8>(CPointer<UInt8>(sup) + Int64(TI64_TYPE_OFFSET)).read() })) {
            ti = sup
        } else {
            return CPointer<Unit>()
        }
    }
    let argsPtr = CPointer<CPointer<Unit>>(rtObjGetTypeArgs(ti))
    if (argsPtr.isNull()) {
        return CPointer<Unit>()
    }
    let funcType = unsafe { argsPtr.read(0) }
    if (funcType.isNull()) {
        return CPointer<Unit>()
    }
    return rtObjGetTypeArgs(funcType)
}

// Keep the pointer conversion inside rt_obj. Freestanding consumers pass
// the uncolored object address and do not need the TypeInfo layout.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtObjHasWrappedEnv(obj: UInt64): Bool {
    let p = unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(obj)) }
    return rtObjIsWrapperClassForAutoEnv(rtObjGetObjClass(p))
}
