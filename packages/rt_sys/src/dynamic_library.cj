// Native module operations. Paths and symbol names are borrowed NUL-terminated strings.
package rt_sys

@When[os != "Windows"]
foreign {
    @FastNative
    func dlopen(path: CPointer<UInt8>, mode: Int32): UInt64
    @FastNative
    func dlsym(handle: UInt64, symbol: CPointer<UInt8>): UInt64
    @FastNative
    func dlclose(handle: UInt64): Int32
}

@When[os == "macOS" || os == "iOS"]
const DL_FLAGS = DARWIN_RTLD_NOW | DARWIN_RTLD_GLOBAL
@When[env == "android" || env == "ohos"]
const DL_FLAGS = MOBILE_RTLD_NOW | MOBILE_RTLD_GLOBAL
@When[os == "Linux" && env != "android" && env != "ohos"]
const DL_FLAGS: Int32 = 2i32 | 0x100i32 // RTLD_NOW | RTLD_GLOBAL

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlopen(path: UInt64): UInt64 {
    let name = unsafe { CPointer<UInt8>() + Int64(path) }
    return sysDlOpen(name)
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlopen(path: UInt64): UInt64 {
    let name = unsafe { CPointer<UInt8>() + Int64(path) }
    return unsafe { dlopen(name, DL_FLAGS) }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlsym(handle: UInt64, symbol: UInt64): UInt64 {
    let name = unsafe { CPointer<UInt8>() + Int64(symbol) }
    return sysDlSym(handle, name)
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlsym(handle: UInt64, symbol: UInt64): UInt64 {
    let name = unsafe { CPointer<UInt8>() + Int64(symbol) }
    return unsafe { dlsym(handle, name) }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlclose(handle: UInt64): Int32 {
    return if (sysDlClose(handle)) { 0i32 } else { -1i32 }
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func osDlclose(handle: UInt64): Int32 {
    return unsafe { dlclose(handle) }
}
