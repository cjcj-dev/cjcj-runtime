// Layer 1c (`rt_loader`) — Pure-Cangjie Mach-O 64-bit Image Parser & dyld Metadata Loader.
//
// Reference anchors:
//   - `Loader/ElfUnloadQuiescence.cpp:1252-1280` (`_dyld_image_count`, `LC_SEGMENT_64`,
//     slide-adjusted `section_64` lookup for `__CJ_METADATA,__cjfuncmap` & `__DATA_CONST,__cjfuncmap3`)
//   - `arch/aarch64_macos/Cjstart.S:47-101` & `arch/x86_64_macos/Cjstart.S:41-95`
//     (exact Mach-O segment & section names for `__DATA_CONST,__cjmetaheader` and all 19 tables)
//
// Design:
//   - The in-memory Mach-O 64-bit parser (`machoIsValid64`, `machoFindSegment`, `machoFindSection`,
//     `machoFindCjMetadataHeader`, `machoContainsAddr`, `machoRegisterFromMapping`, etc.) is
//     100% OS-independent, zero-heap, zero-libc, and testable directly on Linux hosts with
//     synthetic Mach-O buffers!
//   - Live dyld introspection (`machoLocateMainMetadataHeader`, `machoDiscoverAndRegisterAllImages`)
//     is conditionally compiled for `@When[os == "macOS" || os == "iOS"]`.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64}
@When[os == "macOS" || os == "iOS"]
import rt_sys.{sysDyldImageCount, sysDyldImageHeader, sysDyldImageSlide}

// =============================================================================
// 1. Mach-O 64-bit Format Constants (`<mach-o/loader.h>`)
// =============================================================================

public const MACHO_MH_MAGIC_64: UInt32 = 0xFEED_FACFu32
public const MACHO_MH_CIGAM_64: UInt32 = 0xCFFA_EDFEu32

public const MACHO_CPU_TYPE_X86_64: Int32 = 0x0100_0007i32
public const MACHO_CPU_TYPE_ARM64: Int32 = 0x0100_000Ci32

public const MACHO_MH_EXECUTE: UInt32 = 2u32
public const MACHO_MH_DYLIB: UInt32 = 6u32
public const MACHO_MH_BUNDLE: UInt32 = 8u32

public const MACHO_LC_SEGMENT_64: UInt32 = 0x19u32
public const MACHO_LC_SYMTAB: UInt32 = 0x02u32
public const MACHO_LC_MAIN: UInt32 = 0x8000_0028u32

public const MACHO_VM_PROT_READ: Int32 = 0x01i32
public const MACHO_VM_PROT_WRITE: Int32 = 0x02i32
public const MACHO_VM_PROT_EXECUTE: Int32 = 0x04i32

// Byte sizes & field offsets (64-bit Mach-O ABI)
public const MACHO_HEADER64_BYTES: UInt64 = 32u64
public const MACHO_HDR_OFF_MAGIC: UInt64 = 0u64
public const MACHO_HDR_OFF_CPUTYPE: UInt64 = 4u64
public const MACHO_HDR_OFF_CPUSUBTYPE: UInt64 = 8u64
public const MACHO_HDR_OFF_FILETYPE: UInt64 = 12u64
public const MACHO_HDR_OFF_NCMDS: UInt64 = 16u64
public const MACHO_HDR_OFF_SIZEOFCMDS: UInt64 = 20u64
public const MACHO_HDR_OFF_FLAGS: UInt64 = 24u64

public const MACHO_LC_MIN_BYTES: UInt64 = 8u64
public const MACHO_LC_OFF_CMD: UInt64 = 0u64
public const MACHO_LC_OFF_CMDSIZE: UInt64 = 4u64

public const MACHO_SEG64_BYTES: UInt64 = 72u64
public const MACHO_SEG64_OFF_SEGNAME: UInt64 = 8u64
public const MACHO_SEG64_OFF_VMADDR: UInt64 = 24u64
public const MACHO_SEG64_OFF_VMSIZE: UInt64 = 32u64
public const MACHO_SEG64_OFF_FILEOFF: UInt64 = 40u64
public const MACHO_SEG64_OFF_FILESIZE: UInt64 = 48u64
public const MACHO_SEG64_OFF_MAXPROT: UInt64 = 56u64
public const MACHO_SEG64_OFF_INITPROT: UInt64 = 60u64
public const MACHO_SEG64_OFF_NSECTS: UInt64 = 64u64
public const MACHO_SEG64_OFF_FLAGS: UInt64 = 68u64

public const MACHO_SECT64_BYTES: UInt64 = 80u64
public const MACHO_SECT64_OFF_SECTNAME: UInt64 = 0u64
public const MACHO_SECT64_OFF_SEGNAME: UInt64 = 16u64
public const MACHO_SECT64_OFF_ADDR: UInt64 = 32u64
public const MACHO_SECT64_OFF_SIZE: UInt64 = 40u64
public const MACHO_SECT64_OFF_OFFSET: UInt64 = 48u64
public const MACHO_SECT64_OFF_ALIGN: UInt64 = 52u64
public const MACHO_SECT64_OFF_FLAGS: UInt64 = 64u64

public const MACHO_NAME_MAX_LEN: Int64 = 16

// Canonical Cangjie Mach-O section selector IDs for `machoFindCjSectionByKind`
public const MACHO_CJ_SEC_HEADER: Int64 = 0       // __DATA_CONST,__cjmetaheader
public const MACHO_CJ_SEC_FUNC_DESC: Int64 = 1    // __DATA_CONST,__cjmethodinfo
public const MACHO_CJ_SEC_STACK_MAP: Int64 = 2    // __DATA_CONST,__cjstackmap
public const MACHO_CJ_SEC_TYPE_INFO: Int64 = 3    // __CJ_METADATA,__cjtypeinfo
public const MACHO_CJ_SEC_TYPE_TEMPLATE: Int64 = 4 // __CJ_METADATA,__cjtemplate
public const MACHO_CJ_SEC_GC_ROOTS: Int64 = 5     // __DATA_CONST,__cjgcroots
public const MACHO_CJ_SEC_GC_FLAGS: Int64 = 6     // __DATA_CONST,__cjgcflags
public const MACHO_CJ_SEC_FUNC_MAP_LEGACY: Int64 = 7  // __CJ_METADATA,__cjfuncmap
public const MACHO_CJ_SEC_FUNC_MAP_COMPACT: Int64 = 8 // __DATA_CONST,__cjfuncmap3

// =============================================================================
// 2. Value-Typed Mach-O Mapping, Segment & Section Descriptors (mirrors `elf_image.cj`)
// =============================================================================

@C
public struct MachoMapping {
    public var base: UInt64 = 0u64    // Address of `mach_header_64` in memory
    public var size: UInt64 = 0u64    // Readable byte extent covering header + load commands (or full file)
    public var slide: Int64 = 0i64    // ASLR vmaddr slide (`_dyld_get_image_vmaddr_slide`)

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func make(base: UInt64, size: UInt64, slide: Int64): MachoMapping {
        var m = MachoMapping()
        m.base = base
        m.size = size
        m.slide = slide
        return m
    }
}

@C
public struct MachoSegment {
    public var vmaddr: UInt64 = 0u64       // Link-time segment virtual address
    public var runtimeAddr: UInt64 = 0u64  // `vmaddr + slide`
    public var vmsize: UInt64 = 0u64
    public var fileoff: UInt64 = 0u64
    public var filesize: UInt64 = 0u64
    public var maxprot: Int32 = 0i32
    public var initprot: Int32 = 0i32
    public var nsects: UInt32 = 0u32
    public var found: Bool = false
}

@C
public struct MachoSection {
    public var addr: UInt64 = 0u64         // Link-time `section_64::addr`
    public var runtimeAddr: UInt64 = 0u64  // Slide-adjusted runtime VA (`addr + slide`)
    public var size: UInt64 = 0u64         // `section_64::size`
    public var offset: UInt64 = 0u64       // `section_64::offset`
    public var align: UInt32 = 0u32
    public var flags: UInt32 = 0u32
    public var found: Bool = false
}

// =============================================================================
// 3. Pure In-Memory Mach-O 64-bit Header, Segment & Section Parsers
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func machoApplySlide(addr: UInt64, slide: Int64): UInt64 {
    return UInt64(Int64(addr) + slide)
}

// Compares a 16-byte fixed-width Mach-O `segname`/`sectname` field (NUL-padded, NOT guaranteed
// NUL-terminated when length == 16!) against `[name, name + nameLen)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func machoNameEq(fieldAddr: UInt64, name: CPointer<UInt8>, nameLen: Int64): Bool {
    if (nameLen < 0 || nameLen > MACHO_NAME_MAX_LEN) {
        return false
    }
    var i: Int64 = 0
    while (i < nameLen) {
        if (rawReadU8(fieldAddr + UInt64(i)) != unsafe { name.read(i) }) {
            return false
        }
        i = i + 1
    }
    if (nameLen < MACHO_NAME_MAX_LEN) {
        return rawReadU8(fieldAddr + UInt64(nameLen)) == 0u8
    }
    return true
}

// Compares a 16-byte Mach-O name field against two packed little-endian UInt64 words.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func machoNameEqWords(fieldAddr: UInt64, w0: UInt64, w1: UInt64): Bool {
    return rawReadU64(fieldAddr) == w0 && rawReadU64(fieldAddr + 8u64) == w1
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoIsValid64(m: MachoMapping): Bool {
    if (m.base == 0u64 || m.size < MACHO_HEADER64_BYTES) {
        return false
    }
    if (rawReadU32(m.base + MACHO_HDR_OFF_MAGIC) != MACHO_MH_MAGIC_64) {
        return false
    }
    let sizeofcmds = UInt64(rawReadU32(m.base + MACHO_HDR_OFF_SIZEOFCMDS))
    if (sizeofcmds > m.size - MACHO_HEADER64_BYTES) {
        return false
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func machoCpuType(m: MachoMapping): Int32 {
    if (!machoIsValid64(m)) { return 0i32 }
    return Int32(rawReadU32(m.base + MACHO_HDR_OFF_CPUTYPE))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func machoFileType(m: MachoMapping): UInt32 {
    if (!machoIsValid64(m)) { return 0u32 }
    return rawReadU32(m.base + MACHO_HDR_OFF_FILETYPE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func machoNumCmds(m: MachoMapping): UInt32 {
    if (!machoIsValid64(m)) { return 0u32 }
    return rawReadU32(m.base + MACHO_HDR_OFF_NCMDS)
}

// Finds an `LC_SEGMENT_64` load command by exact segment name (`segName`, `segLen` <= 16).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoFindSegment(m: MachoMapping, segName: CPointer<UInt8>, segLen: Int64): MachoSegment {
    var out = MachoSegment()
    if (!machoIsValid64(m) || segLen <= 0 || segLen > MACHO_NAME_MAX_LEN) {
        return out
    }
    let ncmds = UInt64(rawReadU32(m.base + MACHO_HDR_OFF_NCMDS))
    let cmdsEnd = MACHO_HEADER64_BYTES + UInt64(rawReadU32(m.base + MACHO_HDR_OFF_SIZEOFCMDS))
    var off = MACHO_HEADER64_BYTES
    var i = 0u64
    while (i < ncmds && off + MACHO_LC_MIN_BYTES <= cmdsEnd) {
        let lc = m.base + off
        let cmd = rawReadU32(lc + MACHO_LC_OFF_CMD)
        let cmdsize = UInt64(rawReadU32(lc + MACHO_LC_OFF_CMDSIZE))
        if (cmdsize < MACHO_LC_MIN_BYTES || cmdsize > cmdsEnd - off) {
            break
        }
        if (cmd == MACHO_LC_SEGMENT_64 && cmdsize >= MACHO_SEG64_BYTES) {
            if (machoNameEq(lc + MACHO_SEG64_OFF_SEGNAME, segName, segLen)) {
                let vmaddr = rawReadU64(lc + MACHO_SEG64_OFF_VMADDR)
                out.vmaddr = vmaddr
                out.runtimeAddr = machoApplySlide(vmaddr, m.slide)
                out.vmsize = rawReadU64(lc + MACHO_SEG64_OFF_VMSIZE)
                out.fileoff = rawReadU64(lc + MACHO_SEG64_OFF_FILEOFF)
                out.filesize = rawReadU64(lc + MACHO_SEG64_OFF_FILESIZE)
                out.maxprot = Int32(rawReadU32(lc + MACHO_SEG64_OFF_MAXPROT))
                out.initprot = Int32(rawReadU32(lc + MACHO_SEG64_OFF_INITPROT))
                out.nsects = rawReadU32(lc + MACHO_SEG64_OFF_NSECTS)
                out.found = true
                return out
            }
        }
        off = off + cmdsize
        i = i + 1u64
    }
    return out
}

// Finds a `section_64` by exact `(segName, sectName)` across all `LC_SEGMENT_64` commands.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoFindSection(
    m: MachoMapping,
    segName: CPointer<UInt8>,
    segLen: Int64,
    sectName: CPointer<UInt8>,
    sectLen: Int64
): MachoSection {
    var out = MachoSection()
    if (!machoIsValid64(m) || segLen <= 0 || segLen > MACHO_NAME_MAX_LEN ||
        sectLen <= 0 || sectLen > MACHO_NAME_MAX_LEN) {
        return out
    }
    let ncmds = UInt64(rawReadU32(m.base + MACHO_HDR_OFF_NCMDS))
    let cmdsEnd = MACHO_HEADER64_BYTES + UInt64(rawReadU32(m.base + MACHO_HDR_OFF_SIZEOFCMDS))
    var off = MACHO_HEADER64_BYTES
    var i = 0u64
    while (i < ncmds && off + MACHO_LC_MIN_BYTES <= cmdsEnd) {
        let lc = m.base + off
        let cmd = rawReadU32(lc + MACHO_LC_OFF_CMD)
        let cmdsize = UInt64(rawReadU32(lc + MACHO_LC_OFF_CMDSIZE))
        if (cmdsize < MACHO_LC_MIN_BYTES || cmdsize > cmdsEnd - off) {
            break
        }
        if (cmd == MACHO_LC_SEGMENT_64 && cmdsize >= MACHO_SEG64_BYTES) {
            if (machoNameEq(lc + MACHO_SEG64_OFF_SEGNAME, segName, segLen)) {
                let nsects = UInt64(rawReadU32(lc + MACHO_SEG64_OFF_NSECTS))
                let maxSects = (cmdsize - MACHO_SEG64_BYTES) / MACHO_SECT64_BYTES
                let safeSects = if (nsects <= maxSects) { nsects } else { maxSects }
                var j = 0u64
                while (j < safeSects) {
                    let sec = lc + MACHO_SEG64_BYTES + j * MACHO_SECT64_BYTES
                    if (machoNameEq(sec + MACHO_SECT64_OFF_SECTNAME, sectName, sectLen)) {
                        let addr = rawReadU64(sec + MACHO_SECT64_OFF_ADDR)
                        out.addr = addr
                        out.runtimeAddr = machoApplySlide(addr, m.slide)
                        out.size = rawReadU64(sec + MACHO_SECT64_OFF_SIZE)
                        out.offset = UInt64(rawReadU32(sec + MACHO_SECT64_OFF_OFFSET))
                        out.align = rawReadU32(sec + MACHO_SECT64_OFF_ALIGN)
                        out.flags = rawReadU32(sec + MACHO_SECT64_OFF_FLAGS)
                        out.found = true
                        return out
                    }
                    j = j + 1u64
                }
            }
        }
        off = off + cmdsize
        i = i + 1u64
    }
    return out
}

// Fast zero-scratch lookup by packed 16-byte `(segW0, segW1, sectW0, sectW1)` words.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func machoFindSectionWords(
    m: MachoMapping,
    segW0: UInt64,
    segW1: UInt64,
    sectW0: UInt64,
    sectW1: UInt64
): MachoSection {
    var out = MachoSection()
    if (!machoIsValid64(m)) { return out }
    let ncmds = UInt64(rawReadU32(m.base + MACHO_HDR_OFF_NCMDS))
    let cmdsEnd = MACHO_HEADER64_BYTES + UInt64(rawReadU32(m.base + MACHO_HDR_OFF_SIZEOFCMDS))
    var off = MACHO_HEADER64_BYTES
    var i = 0u64
    while (i < ncmds && off + MACHO_LC_MIN_BYTES <= cmdsEnd) {
        let lc = m.base + off
        let cmd = rawReadU32(lc + MACHO_LC_OFF_CMD)
        let cmdsize = UInt64(rawReadU32(lc + MACHO_LC_OFF_CMDSIZE))
        if (cmdsize < MACHO_LC_MIN_BYTES || cmdsize > cmdsEnd - off) {
            break
        }
        if (cmd == MACHO_LC_SEGMENT_64 && cmdsize >= MACHO_SEG64_BYTES &&
            machoNameEqWords(lc + MACHO_SEG64_OFF_SEGNAME, segW0, segW1)) {
            let nsects = UInt64(rawReadU32(lc + MACHO_SEG64_OFF_NSECTS))
            let maxSects = (cmdsize - MACHO_SEG64_BYTES) / MACHO_SECT64_BYTES
            let safeSects = if (nsects <= maxSects) { nsects } else { maxSects }
            var j = 0u64
            while (j < safeSects) {
                let sec = lc + MACHO_SEG64_BYTES + j * MACHO_SECT64_BYTES
                if (machoNameEqWords(sec + MACHO_SECT64_OFF_SECTNAME, sectW0, sectW1)) {
                    let addr = rawReadU64(sec + MACHO_SECT64_OFF_ADDR)
                    out.addr = addr
                    out.runtimeAddr = machoApplySlide(addr, m.slide)
                    out.size = rawReadU64(sec + MACHO_SECT64_OFF_SIZE)
                    out.offset = UInt64(rawReadU32(sec + MACHO_SECT64_OFF_OFFSET))
                    out.align = rawReadU32(sec + MACHO_SECT64_OFF_ALIGN)
                    out.flags = rawReadU32(sec + MACHO_SECT64_OFF_FLAGS)
                    out.found = true
                    return out
                }
                j = j + 1u64
            }
        }
        off = off + cmdsize
        i = i + 1u64
    }
    return out
}

// Packed 16-byte little-endian segment/section names matching `arch/{aarch64,x86_64}_macos/Cjstart.S`:
//   "__DATA_CONST\0\0\0\0" = (0x435f415441445f5f, 0x0000000054534e4f)
//   "__CJ_METADATA\0\0\0"  = (0x4154454d5f4a435f? wait: check exact ASCII bytes below!)
// Exact ASCII verification (little-endian):
//   "__DATA_C" = 5f 5f 44 41 54 41 5f 43 -> 0x435f415441445f5f
//   "ONST\0\0\0\0" = 4f 4e 53 54 00 00 00 00 -> 0x0000000054534e4f
//   "__CJ_MET" = 5f 5f 43 4a 5f 4d 45 54 -> 0x54454d5f4a435f5f
//   "ADATA\0\0\0" = 41 44 41 54 41 00 00 00 -> 0x0000004154414441
const SEG_DATA_CONST_W0: UInt64 = 0x435f415441445f5fu64
const SEG_DATA_CONST_W1: UInt64 = 0x0000000054534e4fu64
const SEG_CJ_META_W0: UInt64 = 0x54454d5f4a435f5fu64
const SEG_CJ_META_W1: UInt64 = 0x0000004154414441u64

// Locates any canonical Cangjie Mach-O metadata section by `MACHO_CJ_SEC_*` ID.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoFindCjSectionByKind(m: MachoMapping, kind: Int64): MachoSection {
    if (kind == MACHO_CJ_SEC_HEADER) {
        // "__cjmeta" (6174656d6a635f5f) + "header\0\0" (0000726564616568)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x6174656d6a635f5fu64, 0x0000726564616568u64)
    }
    if (kind == MACHO_CJ_SEC_FUNC_DESC) {
        // "__cjmeth" (6874656d6a635f5f) + "odinfo\0\0" (00006f666e69646f)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x6874656d6a635f5fu64, 0x00006f666e69646fu64)
    }
    if (kind == MACHO_CJ_SEC_STACK_MAP) {
        // "__cjstac" (636174736a635f5f) + "kmap\0\0\0\0" (0000000070616d6b)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x636174736a635f5fu64, 0x0000000070616d6bu64)
    }
    if (kind == MACHO_CJ_SEC_TYPE_INFO) {
        // "__cjtype" (657079746a635f5f) + "info\0\0\0\0" (000000006f666e69)
        return machoFindSectionWords(m, SEG_CJ_META_W0, SEG_CJ_META_W1,
            0x657079746a635f5fu64, 0x000000006f666e69u64)
    }
    if (kind == MACHO_CJ_SEC_TYPE_TEMPLATE) {
        // "__cjtemp" (706d65746a635f5f) + "late\0\0\0\0" (000000006574616c)
        return machoFindSectionWords(m, SEG_CJ_META_W0, SEG_CJ_META_W1,
            0x706d65746a635f5fu64, 0x000000006574616cu64)
    }
    if (kind == MACHO_CJ_SEC_GC_ROOTS) {
        // "__cjgcro" (6f7263676a635f5f) + "ots\0\0\0\0\0" (000000000073746f)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x6f7263676a635f5fu64, 0x000000000073746fu64)
    }
    if (kind == MACHO_CJ_SEC_GC_FLAGS) {
        // "__cjgcfl" (6c6663676a635f5f) + "ags\0\0\0\0\0" (0000000000736761)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x6c6663676a635f5fu64, 0x0000000000736761u64)
    }
    if (kind == MACHO_CJ_SEC_FUNC_MAP_LEGACY) {
        // "__cjfunc" (636e75666a635f5f) + "map\0\0\0\0\0" (000000000070616d)
        return machoFindSectionWords(m, SEG_CJ_META_W0, SEG_CJ_META_W1,
            0x636e75666a635f5fu64, 0x000000000070616du64)
    }
    if (kind == MACHO_CJ_SEC_FUNC_MAP_COMPACT) {
        // "__cjfunc" (636e75666a635f5f) + "map3\0\0\0\0" (000000003370616d)
        return machoFindSectionWords(m, SEG_DATA_CONST_W0, SEG_DATA_CONST_W1,
            0x636e75666a635f5fu64, 0x000000003370616du64)
    }
    return MachoSection()
}

// Returns true when the entire half-open range `[addr, addr + size)` lies inside
// a single mapped (`initprot != 0`, `vmsize != 0`), non-wrapping `LC_SEGMENT_64` of `m`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoContainsRange(m: MachoMapping, addr: UInt64, size: UInt64): Bool {
    if (!machoIsValid64(m) || addr == 0u64 || size == 0u64) { return false }
    if (size - 1u64 > !0u64 - addr) { return false }
    let ncmds = UInt64(rawReadU32(m.base + MACHO_HDR_OFF_NCMDS))
    let cmdsEnd = MACHO_HEADER64_BYTES + UInt64(rawReadU32(m.base + MACHO_HDR_OFF_SIZEOFCMDS))
    var off = MACHO_HEADER64_BYTES
    var i = 0u64
    while (i < ncmds && off + MACHO_LC_MIN_BYTES <= cmdsEnd) {
        let lc = m.base + off
        let cmd = rawReadU32(lc + MACHO_LC_OFF_CMD)
        let cmdsize = UInt64(rawReadU32(lc + MACHO_LC_OFF_CMDSIZE))
        if (cmdsize < MACHO_LC_MIN_BYTES || cmdsize > cmdsEnd - off) {
            break
        }
        if (cmd == MACHO_LC_SEGMENT_64 && cmdsize >= MACHO_SEG64_BYTES) {
            let initprot = Int32(rawReadU32(lc + MACHO_SEG64_OFF_INITPROT))
            let vmsize = rawReadU64(lc + MACHO_SEG64_OFF_VMSIZE)
            if (initprot != 0i32 && vmsize != 0u64) {
                let start = machoApplySlide(rawReadU64(lc + MACHO_SEG64_OFF_VMADDR), m.slide)
                if (vmsize - 1u64 <= !0u64 - start && addr >= start) {
                    let delta = addr - start
                    if (delta < vmsize && size <= vmsize - delta) {
                        return true
                    }
                }
            }
        }
        off = off + cmdsize
        i = i + 1u64
    }
    return false
}

// Returns true when `addr` lies inside any mapped (`initprot != 0`, `vmsize != 0`)
// `LC_SEGMENT_64` of `m` (slide-adjusted; mirrors `ElfUnloadQuiescence.cpp:1260-1265`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoContainsAddr(m: MachoMapping, addr: UInt64): Bool {
    return machoContainsRange(m, addr, 1u64)
}

// Locates the slide-adjusted `CJFileHeaderV2` address inside `__DATA_CONST,__cjmetaheader`.
// Validates `CJ_HDR_SIZE_V2` and `cjHeaderIsValid(hdr)`. Returns 0 if absent or invalid.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoFindCjMetadataHeader(m: MachoMapping): UInt64 {
    let sec = machoFindCjSectionByKind(m, MACHO_CJ_SEC_HEADER)
    if (!sec.found || sec.size < CJ_HDR_SIZE_V2) {
        return 0u64
    }
    let hdr = sec.runtimeAddr
    if (!machoContainsRange(m, hdr, CJ_HDR_SIZE_V2)) {
        return 0u64
    }
    if (!cjHeaderIsValid(hdr)) {
        return 0u64
    }
    return hdr
}

// Discovers `__DATA_CONST,__cjmetaheader` from `m` and registers it with `loaderRegisterImage`.
// Returns slot index (>= 0) or negative `LOADER_ERR_*`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoRegisterFromMapping(m: MachoMapping): Int64 {
    let hdr = machoFindCjMetadataHeader(m)
    if (hdr == 0u64) {
        return LOADER_ERR_BAD_HEADER
    }
    return loaderRegisterImage(hdr)
}

// =============================================================================
// 4. Live Darwin / iOS dyld Image Discovery (`@When[os == "macOS" || os == "iOS"]`)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoMappingFromDyldHeader(hdrAddr: UInt64, slide: Int64): MachoMapping {
    if (hdrAddr == 0u64 || rawReadU32(hdrAddr + MACHO_HDR_OFF_MAGIC) != MACHO_MH_MAGIC_64) {
        return MachoMapping()
    }
    let sizeofcmds = UInt64(rawReadU32(hdrAddr + MACHO_HDR_OFF_SIZEOFCMDS))
    return MachoMapping.make(hdrAddr, MACHO_HEADER64_BYTES + sizeofcmds, slide)
}

// Self-discovery of the main Mach-O executable's metadata header (Darwin counterpart to
// `elfLocateMainMetadataHeader` in `elf_image.cj`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoLocateMainMetadataHeader(): UInt64 {
    let count = sysDyldImageCount()
    if (count == 0u32) { return 0u64 }
    let hdrAddr = sysDyldImageHeader(0u32)
    let slide = sysDyldImageSlide(0u32)
    let m = machoMappingFromDyldHeader(hdrAddr, slide)
    return machoFindCjMetadataHeader(m)
}

// Scans all currently loaded dyld images and registers every Cangjie Mach-O image.
// Returns the number of images successfully registered.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func machoDiscoverAndRegisterAllImages(): UInt64 {
    let count = sysDyldImageCount()
    var registered = 0u64
    var i = 0u32
    while (i < count) {
        let hdrAddr = sysDyldImageHeader(i)
        let slide = sysDyldImageSlide(i)
        let m = machoMappingFromDyldHeader(hdrAddr, slide)
        let hdr = machoFindCjMetadataHeader(m)
        if (hdr != 0u64) {
            if (loaderRegisterImage(hdr) >= 0) {
                registered = registered + 1u64
            }
        }
        i = i + 1u32
    }
    return registered
}
