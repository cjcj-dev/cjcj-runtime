// Layer 1a (`rt_mem`) — Zero-Cost Raw Address, Typed `RawPtr<T>` & Bulk Memory Helpers
//
// Invariants (DESIGN.md I1, I2):
//   - Every helper carries @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec.
//   - Operates strictly on addrspace(0) `UInt64` / `CPointer<T>` (never managed `addrspace(1)`
//     GC references), preventing recursive ZGC load/store barriers.

package rt_mem

@C
public struct RawAddr {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func null(): RawAddr {
        return RawAddr()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func make(addr: UInt64): RawAddr {
        var a = RawAddr()
        a.raw = addr
        return a
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isNull(): Bool {
        return raw == 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isNotNull(): Bool {
        return raw != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func alignUp(align: UInt64): RawAddr {
        let mask = align - 1u64
        return RawAddr.make((raw + mask) & (!mask))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func alignDown(align: UInt64): RawAddr {
        let mask = align - 1u64
        return RawAddr.make(raw & (!mask))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isAligned(align: UInt64): Bool {
        return (raw & (align - 1u64)) == 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func addBytes(bytes: UInt64): RawAddr {
        return RawAddr.make(raw + bytes)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func subBytes(bytes: UInt64): RawAddr {
        return RawAddr.make(raw - bytes)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func toBytePtr(): CPointer<UInt8> {
        let zero = CPointer<UInt8>()
        return unsafe { zero + Int64(raw) }
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func toU32Ptr(): CPointer<UInt32> {
        return CPointer<UInt32>(toBytePtr())
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func toU64Ptr(): CPointer<UInt64> {
        return CPointer<UInt64>(toBytePtr())
    }
}

// Generic zero-cost typed bare pointer wrapper (`RawPtr<T>`) for L1..L3 runtime structs
public struct RawPtr<T> where T <: CType {
    public var ptr: CPointer<T> = CPointer<T>()

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func null(): RawPtr<T> {
        return RawPtr<T>()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func wrap(p: CPointer<T>): RawPtr<T> {
        var r = RawPtr<T>()
        r.ptr = p
        return r
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func fromAddr(addr: UInt64): RawPtr<T> {
        let zero = CPointer<UInt8>()
        var r = RawPtr<T>()
        r.ptr = CPointer<T>(unsafe { zero + Int64(addr) })
        return r
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func rawU64(): UInt64 {
        return UInt64(ptr.toUIntNative())
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func addr(): RawAddr {
        return RawAddr.make(UInt64(ptr.toUIntNative()))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isNull(): Bool {
        return ptr.isNull()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isNotNull(): Bool {
        return ptr.isNotNull()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func add(elems: Int64): RawPtr<T> {
        return RawPtr<T>.wrap(unsafe { ptr + elems })
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func byteOffset(deltaBytes: Int64): RawPtr<T> {
        let base = Int64(ptr.toUIntNative())
        return RawPtr<T>.fromAddr(UInt64(base + deltaBytes))
    }

    // Note: In cjc 0.0.6, unspecialized generic `T <: CType` value returns/writes emit
    // `llvm.cj.alloca.generic` & generic payload intrinsic stubs in the polymorphic body,
    // while `@Frozen` monomorphizes & inlines at concrete `@NoHeapAlloc @NoWriteBarrierRec`
    // call sites with 0 heap allocations and 0 GC barriers!
    @OverflowWrapping
    @NoStackGrow
    @Frozen
    public func read(): T {
        return unsafe { ptr.read() }
    }

    @OverflowWrapping
    @NoStackGrow
    @Frozen
    public func write(value: T): Unit {
        unsafe { ptr.write(value) }
    }

    @OverflowWrapping
    @NoStackGrow
    @Frozen
    public func readAt(index: Int64): T {
        return unsafe { ptr.read(index) }
    }

    @OverflowWrapping
    @NoStackGrow
    @Frozen
    public func writeAt(index: Int64, value: T): Unit {
        unsafe { ptr.write(index, value) }
    }
}

// Concrete `@NoHeapAlloc`-verified scalar load/store helpers (zero `alloca.generic` stubs)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawReadU8(addr: UInt64): UInt8 {
    return unsafe { RawAddr.make(addr).toBytePtr().read() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawWriteU8(addr: UInt64, val: UInt8): Unit {
    unsafe { RawAddr.make(addr).toBytePtr().write(val) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawReadU32(addr: UInt64): UInt32 {
    return unsafe { RawAddr.make(addr).toU32Ptr().read() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawWriteU32(addr: UInt64, val: UInt32): Unit {
    unsafe { RawAddr.make(addr).toU32Ptr().write(val) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawReadU64(addr: UInt64): UInt64 {
    return unsafe { RawAddr.make(addr).toU64Ptr().read() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawWriteU64(addr: UInt64, val: UInt64): Unit {
    unsafe { RawAddr.make(addr).toU64Ptr().write(val) }
}

// =============================================================================
// Zero-Libc Bulk Raw Memory Operations (64-bit word stride + byte tail)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rawMemSet(dstAddr: UInt64, byteVal: UInt8, bytes: UInt64): Unit {
    if (dstAddr == 0u64 || bytes == 0u64) {
        return
    }
    let b = UInt64(byteVal)
    let word8 = b | (b << 8u64) | (b << 16u64) | (b << 24u64) |
                (b << 32u64) | (b << 40u64) | (b << 48u64) | (b << 56u64)
    let dst8 = RawAddr.make(dstAddr).toBytePtr()
    var i: UInt64 = 0u64
    let wordLimit = bytes & (!7u64)
    let dst64 = CPointer<UInt64>(dst8)
    while (i < wordLimit) {
        unsafe { dst64.write(Int64(i >> 3u64), word8) }
        i = i + 8u64
    }
    while (i < bytes) {
        unsafe { dst8.write(Int64(i), byteVal) }
        i = i + 1u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawMemZero(dstAddr: UInt64, bytes: UInt64): Unit {
    rawMemSet(dstAddr, 0u8, bytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rawMemCopy(dstAddr: UInt64, srcAddr: UInt64, bytes: UInt64): Unit {
    if (bytes == 0u64 || dstAddr == srcAddr) {
        return
    }
    let dst8 = RawAddr.make(dstAddr).toBytePtr()
    let src8 = RawAddr.make(srcAddr).toBytePtr()
    let dst64 = CPointer<UInt64>(dst8)
    let src64 = CPointer<UInt64>(src8)
    let wordLimit = bytes & (!7u64)
    var i: UInt64 = 0u64
    while (i < wordLimit) {
        let idx = Int64(i >> 3u64)
        let w = unsafe { src64.read(idx) }
        unsafe { dst64.write(idx, w) }
        i = i + 8u64
    }
    while (i < bytes) {
        let b = unsafe { src8.read(Int64(i)) }
        unsafe { dst8.write(Int64(i), b) }
        i = i + 1u64
    }
}

// Overlap-safe move (`memmove` semantics without libc)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rawMemMove(dstAddr: UInt64, srcAddr: UInt64, bytes: UInt64): Unit {
    if (bytes == 0u64 || dstAddr == srcAddr) {
        return
    }
    if (dstAddr < srcAddr || dstAddr >= srcAddr + bytes) {
        rawMemCopy(dstAddr, srcAddr, bytes)
        return
    }
    let dst8 = RawAddr.make(dstAddr).toBytePtr()
    let src8 = RawAddr.make(srcAddr).toBytePtr()
    var rem = bytes
    while (rem > 0u64) {
        rem = rem - 1u64
        let b = unsafe { src8.read(Int64(rem)) }
        unsafe { dst8.write(Int64(rem), b) }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rawMemCompare(aAddr: UInt64, bAddr: UInt64, bytes: UInt64): Int32 {
    if (bytes == 0u64 || aAddr == bAddr) {
        return 0i32
    }
    let a8 = RawAddr.make(aAddr).toBytePtr()
    let b8 = RawAddr.make(bAddr).toBytePtr()
    var i: UInt64 = 0u64
    while (i < bytes) {
        let va = unsafe { a8.read(Int64(i)) }
        let vb = unsafe { b8.read(Int64(i)) }
        if (va != vb) {
            return if (va < vb) { -1i32 } else { 1i32 }
        }
        i = i + 1u64
    }
    return 0i32
}
