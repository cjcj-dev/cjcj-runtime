// Darwin virtual memory and file I/O.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// Virtual Memory PAL (mmap / mprotect / madvise / Mach VM multi-mapping)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDarwinTaskSelf(): UInt32 {
    return unsafe { task_self_trap() }
}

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
    if (sizeBytes == 0u64) { return 0u64 }
    let pgMask = DARWIN_DEFAULT_PAGE_SIZE - 1u64
    let alignedSize = (sizeBytes + pgMask) & (!pgMask)
    let flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    let fd = if (vmTag > 0i32) { darwinVmMakeTag(vmTag) } else { -1i32 }
    if (alignedSize < sizeBytes) { return 0u64 }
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
    if (sizeBytes == 0u64) { return 0u64 }
    let pgMask = DARWIN_DEFAULT_PAGE_SIZE - 1u64
    let alignedSize = (sizeBytes + pgMask) & (!pgMask)
    if (alignedSize < sizeBytes) { return 0u64 }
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
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    // ZGC BSD pattern (`zPhysicalMemoryBacking_bsd.cpp:106`): commit in-place via
    // `mmap(MAP_FIXED | MAP_ANON | MAP_PRIVATE, PROT_READ | PROT_WRITE)` or `mprotect`.
    let r = sysMmap(addr, sizeBytes, VMEM_PROT_RW,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS,
        darwinVmMakeTag(DARWIN_VM_TAG_CANGJIE_HEAP), 0u64)
    if (r.isOk()) { return true }
    return sysMprotect(addr, sizeBytes, VMEM_PROT_RW).isOk()
}

// Releases physical backing pages while keeping virtual reservation (`zPhysicalMemoryBacking_bsd.cpp:144`).
// Uses `MADV_FREE_REUSABLE` (reclaims dirty pages on Darwin), falling back to `MADV_FREE`.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    if (sysMadvise(addr, sizeBytes, VMEM_MADV_FREE_REUSABLE).isOk()) {
        return true
    }
    return sysMadvise(addr, sizeBytes, VMEM_MADV_FREE).isOk()
}

// Unmaps backing memory while preserving the virtual address reservation (`zPhysicalMemoryBacking_bsd.cpp:173`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemUnmapKeepReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    let r = sysMmap(addr, sizeBytes, VMEM_PROT_NONE,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE,
        -1i32, 0u64)
    return r.isOk()
}

// ZGC colored-pointer multi-mapping alias (`zPhysicalMemoryBacking_bsd.cpp:54-71`):
// Maps physical backing at `[fromAddr, fromAddr + sizeBytes)` onto `[toAddr, toAddr + sizeBytes)`
// with shared physical pages (`copy = FALSE`, `VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE`).
@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDarwinRemap(fromAddr: UInt64, toAddr: UInt64, sizeBytes: UInt64): Bool {
    if (fromAddr == 0u64 || toAddr == 0u64 || sizeBytes == 0u64) { return false }
    var targetAddr = toAddr
    var curProt = 0i32
    var maxProt = 0i32
    let task = sysDarwinTaskSelf()
    let kr = unsafe {
        mach_vm_remap(
            task,
            CPointer<UInt64>(inout targetAddr),
            sizeBytes,
            0u64,
            DARWIN_VM_FLAGS_FIXED | DARWIN_VM_FLAGS_OVERWRITE,
            task,
            fromAddr,
            0i32,
            CPointer<Int32>(inout curProt),
            CPointer<Int32>(inout maxProt),
            DARWIN_VM_INHERIT_COPY
        )
    }
    return kr == DARWIN_KERN_SUCCESS
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDarwinRemap(fromAddr: UInt64, toAddr: UInt64, sizeBytes: UInt64): Bool {
    if (fromAddr == 0u64 || toAddr == 0u64 || sizeBytes == 0u64) { return false }
    var targetAddr = toAddr
    var curProt = 0i32
    var maxProt = 0i32
    let task = sysDarwinTaskSelf()
    let kr = unsafe {
        vm_remap(
            task,
            CPointer<UInt64>(inout targetAddr),
            sizeBytes,
            0u64,
            DARWIN_VM_FLAGS_FIXED | DARWIN_VM_FLAGS_OVERWRITE,
            task,
            fromAddr,
            0i32,
            CPointer<Int32>(inout curProt),
            CPointer<Int32>(inout maxProt),
            DARWIN_VM_INHERIT_COPY
        )
    }
    return kr == DARWIN_KERN_SUCCESS
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_NONE).isOk()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    return addr != 0u64 && sizeBytes != 0u64 && sysMunmap(addr, sizeBytes).isOk()
}
