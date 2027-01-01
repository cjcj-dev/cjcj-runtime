// Darwin hardware queries, dynamic linking and dyld image inspection.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// System Hardware Queries (`sysctlbyname` & `getloadavg`)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinCpuCount(): UInt32 {
    // "hw.ncpu\0" = 0x007570636e2e7768 (little-endian)
    var nameWord = 0x007570636e2e7768u64
    var ncpu = 0u32
    var len = UIntNative(4)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWord),
            CPointer<UInt8>(inout ncpu),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && ncpu > 0u32) { return ncpu }
    return 1u32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinTotalMemoryBytes(): UInt64 {
    // "hw.memsize\0" = "hw.memsi" (0x69736d656d2e7768) + "ze\0" (0x000000000000657a)
    var nameWords: VArray<UInt64, $2> = [0x69736d656d2e7768u64, 0x000000000000657au64]
    var memSize = 0u64
    var len = UIntNative(8)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWords),
            CPointer<UInt8>(inout memSize),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && memSize > 0u64) { return memSize }
    return 1024u64 * 1024u64 * 1024u64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinPageSize(): UInt64 {
    // "hw.pagesize\0" = "hw.pages" (0x73656761702e7768) + "ize\0" (0x0000000000657a69)
    var nameWords: VArray<UInt64, $2> = [0x73656761702e7768u64, 0x0000000000657a69u64]
    var pgSize = 0u32
    var len = UIntNative(4)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWords),
            CPointer<UInt8>(inout pgSize),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && pgSize >= 4096u32) { return UInt64(pgSize) }
    return DARWIN_DEFAULT_PAGE_SIZE
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinLoadAvg(outPtr: CPointer<Float64>, nelem: Int32): Int32 {
    return unsafe { getloadavg(outPtr, nelem) }
}

// =============================================================================
// Dynamic Loader & dyld Introspection Wrappers
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlOpen(path: CPointer<UInt8>, mode: Int32): UInt64 {
    return unsafe { dlopen(path, mode) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlSym(handle: UInt64, symbol: CPointer<UInt8>): UInt64 {
    return unsafe { dlsym(handle, symbol) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlClose(handle: UInt64): Int32 {
    return unsafe { dlclose(handle) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlAddr(addr: UInt64, info: CPointer<DarwinDlInfo>): Bool {
    return unsafe { dladdr(addr, info) } != 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageCount(): UInt32 { return unsafe { _dyld_image_count() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageHeader(index: UInt32): UInt64 { return unsafe { _dyld_get_image_header(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageSlide(index: UInt32): Int64 { return unsafe { _dyld_get_image_vmaddr_slide(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageName(index: UInt32): CPointer<UInt8> { return unsafe { _dyld_get_image_name(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDyldRegisterAddImage(callbackFn: UInt64): Unit {
    unsafe { _dyld_register_func_for_add_image(callbackFn) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDyldRegisterRemoveImage(callbackFn: UInt64): Unit {
    unsafe { _dyld_register_func_for_remove_image(callbackFn) }
}
