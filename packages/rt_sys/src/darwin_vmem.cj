// Darwin virtual memory and file I/O.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// Virtual Memory PAL (mmap / mprotect / madvise)
// =============================================================================

// Packs Darwin `VM_MAKE_TAG(tag)` into the `fd` argument of anonymous `mmap(2)`
// (`Base/SysCall.h:49-62`: `VM_MAKE_TAG(246)` tags Cangjie heap regions in `vmmap`/`xctrace`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func darwinVmMakeTag(vmTag: Int32): Int32 {
    return Int32(UInt32(vmTag & 0xFFi32) << 24u32)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMmap(addrHint: UInt64, length: UInt64, prot: Int32, flags: Int32,
    fd: Int32, offset: UInt64): SysResult {
    let p = unsafe { mmap(addrHint, UIntNative(length), prot, flags, fd, IntNative(offset)) }
    if (p == DARWIN_MAP_FAILED) {
        return sysDarwinErrno()
    }
    return SysResult.make(Int64(p))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    let r = unsafe { munmap(addr, UIntNative(length)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    let r = unsafe { mprotect(addr, UIntNative(length), prot) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    let r = unsafe { madvise(addr, UIntNative(length), advice) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClose(fd: Int32): SysResult {
    let r = unsafe { close(fd) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysRead(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { read(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { write(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinAlignUpPage(sizeBytes: UInt64): UInt64 {
    if (sizeBytes == 0u64) { return 0u64 }
    let pgMask = DARWIN_DEFAULT_PAGE_SIZE - 1u64
    let aligned = (sizeBytes + pgMask) & (!pgMask)
    return if (aligned < sizeBytes) { 0u64 } else { aligned }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinAlignedRange(addr: UInt64, sizeBytes: UInt64): UInt64 {
    if (addr == 0u64) { return 0u64 }
    let alignedSize = darwinAlignUpPage(sizeBytes)
    if (alignedSize == 0u64 || alignedSize > !0u64 - addr) { return 0u64 }
    return alignedSize
}

// Reserves address space without committing physical backing (`PROT_NONE | MAP_NORESERVE`).
// Aligns length up to Darwin's hardware page granularity (16 KiB on Apple Silicon, 4 KiB on x64).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    return vmemReserveTagged(addrHint, sizeBytes, DARWIN_VM_TAG_CANGJIE_HEAP)
}

// Reserves a VM-tagged anonymous range (e.g. `DARWIN_VM_TAG_CANGJIE_HEAP = 246`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserveTagged(addrHint: UInt64, sizeBytes: UInt64, vmTag: Int32): UInt64 {
    let alignedSize = darwinAlignUpPage(sizeBytes)
    if (alignedSize == 0u64) { return 0u64 }
    if (addrHint != 0u64 && alignedSize > !0u64 - addrHint) { return 0u64 }
    let flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    let fd = if (vmTag > 0i32 && vmTag <= 255i32) { darwinVmMakeTag(vmTag) } else { -1i32 }
    let r = sysMmap(addrHint, alignedSize, VMEM_PROT_NONE, flags, fd, 0u64)
    if (!r.isOk()) { return 0u64 }
    if (addrHint != 0u64 && r.valU64() != addrHint) {
        let _ = sysMunmap(r.valU64(), alignedSize)
        return 0u64
    }
    return r.valU64()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    let alignedSize = darwinAlignUpPage(sizeBytes)
    if (alignedSize == 0u64) { return 0u64 }
    let r = sysMmap(0u64, alignedSize, VMEM_PROT_RW,
        VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    let alignedSize = darwinAlignedRange(addr, sizeBytes)
    if (alignedSize == 0u64) { return false }
    // ZGC BSD pattern (`zPhysicalMemoryBacking_bsd.cpp:94-112`): commit in-place via
    // `mmap(MAP_FIXED | MAP_ANON | MAP_PRIVATE, PROT_READ | PROT_WRITE)` or `mprotect`.
    let r = sysMmap(addr, alignedSize, VMEM_PROT_RW,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS,
        darwinVmMakeTag(DARWIN_VM_TAG_CANGJIE_HEAP), 0u64)
    if (r.isOk()) { return true }
    return sysMprotect(addr, alignedSize, VMEM_PROT_RW).isOk()
}

// Releases physical backing pages while keeping virtual reservation.
// Uses `MADV_FREE_REUSABLE` (reclaims dirty pages on Darwin), falling back to `MADV_FREE`.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    let alignedSize = darwinAlignedRange(addr, sizeBytes)
    if (alignedSize == 0u64) { return false }
    if (sysMadvise(addr, alignedSize, VMEM_MADV_FREE_REUSABLE).isOk()) {
        return true
    }
    return sysMadvise(addr, alignedSize, VMEM_MADV_FREE).isOk()
}

// Replaces a committed range with a fresh inaccessible reservation (`zPhysicalMemoryBacking_bsd.cpp:137-152`).
// Unlike discard plus guard, one call drops the old VM object, so a later commit can never see its stale contents.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemUncommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    let alignedSize = darwinAlignedRange(addr, sizeBytes)
    if (alignedSize == 0u64) { return false }
    return sysMmap(addr, alignedSize, VMEM_PROT_NONE,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE,
        darwinVmMakeTag(DARWIN_VM_TAG_CANGJIE_HEAP), 0u64).isOk()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    let alignedSize = darwinAlignedRange(addr, sizeBytes)
    if (alignedSize == 0u64) { return false }
    return sysMprotect(addr, alignedSize, VMEM_PROT_NONE).isOk()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    let alignedSize = darwinAlignedRange(addr, sizeBytes)
    if (alignedSize == 0u64) { return false }
    return sysMunmap(addr, alignedSize).isOk()
}
