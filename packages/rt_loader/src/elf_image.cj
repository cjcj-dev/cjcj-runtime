// Layer 1c (`rt_loader`) — Zero-libc ELF64 self-image inspection (Linux).
//
// Purpose:
//   1. Runtime self-discovery of the main executable's `cjmeta_header` without `dlsym`
//      (C++ equivalent: `StackManager.cpp:362-392` `IsMainExecutableCangjie`, which uses
//      `__start_cjmeta_header` / `dlsym(RTLD_DEFAULT, "_CJMetadataStart")`).
//   2. An independent oracle for tests: the section table read from `/proc/self/exe` must agree
//      byte-for-byte with the relocated ranges the linker wrote into `CJFileHeaderV2`.
//
// Everything is done with raw syscalls (`openat`, `lseek`, `mmap`, `read`, `close`) and reads of
// mapped memory: no heap, no libc, no `String`.

package rt_loader

@When[os == "Linux" || env == "ohos"]
import rt_sys.{
    sysSyscall3,
    sysSyscall4,
    sysMmap,
    sysMunmap,
    sysClose,
    sysRead,
    VMEM_PROT_READ,
    VMEM_MAP_PRIVATE
}
import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU64}

@When[(os == "Linux" || env == "ohos") && arch == "x86_64"]
const ELF_SYS_OPENAT: Int64 = 257
@When[(os == "Linux" || env == "ohos") && arch == "x86_64"]
const ELF_SYS_LSEEK: Int64 = 8
@When[(os == "Linux" || env == "ohos") && arch == "aarch64"]
const ELF_SYS_OPENAT: Int64 = 56
@When[(os == "Linux" || env == "ohos") && arch == "aarch64"]
const ELF_SYS_LSEEK: Int64 = 62

const ELF_AT_FDCWD: Int64 = -100
const ELF_O_RDONLY_CLOEXEC: Int64 = 0x80000 // O_RDONLY | O_CLOEXEC
const ELF_SEEK_END: Int64 = 2

public const ELF_AT_PHDR: UInt64 = 3u64
public const ELF_AT_PHENT: UInt64 = 4u64
public const ELF_AT_PHNUM: UInt64 = 5u64
public const ELF_AT_ENTRY: UInt64 = 9u64

public const ELF_PT_LOAD: UInt32 = 1u32
public const ELF_PT_PHDR: UInt32 = 6u32

@C
public struct ElfMapping {
    public var base: UInt64 = 0u64
    public var size: UInt64 = 0u64
}

@C
public struct ElfSection {
    public var addr: UInt64 = 0u64   // sh_addr (link-time virtual address)
    public var size: UInt64 = 0u64   // sh_size
    public var offset: UInt64 = 0u64 // sh_offset
    public var found: Bool = false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func readU16(addr: UInt64): UInt64 {
    return UInt64(rawReadU8(addr)) | (UInt64(rawReadU8(addr + 1u64)) << 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ptrOf(addr: UInt64): CPointer<UInt8> {
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func elfRangeValid(off: UInt64, len: UInt64, total: UInt64): Bool {
    return off <= total && len <= total - off
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func elfCStrEqualsBounded(lhs: UInt64, limit: UInt64, rhs: UInt64): Bool {
    var i = 0u64
    while (i < limit) {
        let c = rawReadU8(lhs + i)
        if (c != rawReadU8(rhs + i)) {
            return false
        }
        if (c == 0u8) {
            return true
        }
        i += 1u64
    }
    return false
}

// Writes "/proc/self/exe\0" (which == 0) or "/proc/self/auxv\0" (which == 1) at `dst` (>= 16 B).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func writeProcPath(dst: UInt64, which: Int32): Unit {
    rawWriteU64(dst, 0x65732f636f72702fu64) // "/proc/se"
    if (which == 0i32) {
        rawWriteU64(dst + 8u64, 0x00006578652f666cu64) // "lf/exe\0\0"
    } else {
        rawWriteU64(dst + 8u64, 0x00767875612f666cu64) // "lf/auxv\0"
    }
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func openReadOnly(pathAddr: UInt64): Int32 {
    let r = sysSyscall4(ELF_SYS_OPENAT, ELF_AT_FDCWD, Int64(pathAddr), ELF_O_RDONLY_CLOEXEC, 0)
    if (r.isErr()) {
        return -1i32
    }
    return r.valI32()
}

// Maps a whole file read-only. `pathAddr` = NUL-terminated path. Returns base 0 on failure.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfMapFile(pathAddr: UInt64): ElfMapping {
    var m = ElfMapping()
    let fd = openReadOnly(pathAddr)
    if (fd < 0i32) {
        return m
    }
    let sz = sysSyscall3(ELF_SYS_LSEEK, Int64(fd), 0, ELF_SEEK_END)
    if (sz.isErr() || sz.raw <= 64) {
        let _ = sysClose(fd)
        return m
    }
    let r = sysMmap(0u64, sz.valU64(), VMEM_PROT_READ, VMEM_MAP_PRIVATE, fd, 0u64)
    let _ = sysClose(fd)
    if (r.isErr()) {
        return m
    }
    m.base = r.valU64()
    m.size = sz.valU64()
    return m
}

@When[os != "Linux" && env != "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfMapFile(_: UInt64): ElfMapping {
    return ElfMapping()
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfUnmap(m: ElfMapping): Unit {
    if (m.base != 0u64) {
        let _ = sysMunmap(m.base, m.size)
    }
}

@When[os != "Linux" && env != "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfUnmap(_: ElfMapping): Unit {}

// Maps `/proc/self/exe` using `scratch` (>= 16 writable bytes) for the path.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfMapSelfExe(scratch: UInt64): ElfMapping {
    writeProcPath(scratch, 0i32)
    return elfMapFile(scratch)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfIsValid64(m: ElfMapping): Bool {
    if (m.base == 0u64 || m.size < 64u64) {
        return false
    }
    // "\x7fELF", ELFCLASS64 (2), ELFDATA2LSB (1)
    return rawReadU32(m.base) == 0x464c457fu32 && rawReadU8(m.base + 4u64) == 2u8 && rawReadU8(m.base + 5u64) == 1u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfEntry(m: ElfMapping): UInt64 {
    return rawReadU64(m.base + 24u64)
}

// Finds a section by exact name (`name` = `nameLen` bytes, no NUL needed).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfFindSection(m: ElfMapping, name: CPointer<UInt8>, nameLen: Int64): ElfSection {
    var res = ElfSection()
    if (!elfIsValid64(m) || nameLen < 0) {
        return res
    }
    let uNameLen = UInt64(nameLen)
    let shoff = rawReadU64(m.base + 40u64)
    let shentsize = readU16(m.base + 58u64)
    let shnum = readU16(m.base + 60u64)
    let shstrndx = readU16(m.base + 62u64)
    if (shoff == 0u64 || shentsize < 64u64 || shstrndx >= shnum || !elfRangeValid(shoff, shnum * shentsize, m.size)) {
        return res
    }
    let strHdr = m.base + shoff + shstrndx * shentsize
    let strOff = rawReadU64(strHdr + 24u64)
    let strSize = rawReadU64(strHdr + 32u64)
    if (!elfRangeValid(strOff, strSize, m.size)) {
        return res
    }
    var i = 0u64
    while (i < shnum) {
        let sh = m.base + shoff + i * shentsize
        let nameOff = UInt64(rawReadU32(sh))
        if (uNameLen < strSize && nameOff < strSize - uNameLen) {
            let p = m.base + strOff + nameOff
            var k: Int64 = 0
            var eq = true
            while (k < nameLen) {
                if (rawReadU8(p + UInt64(k)) != unsafe { name.read(k) }) {
                    eq = false
                    break
                }
                k = k + 1
            }
            if (eq && rawReadU8(p + uNameLen) == 0u8) {
                res.addr = rawReadU64(sh + 16u64)
                res.offset = rawReadU64(sh + 24u64)
                res.size = rawReadU64(sh + 32u64)
                res.found = true
                return res
            }
        }
        i = i + 1u64
    }
    return res
}

// Reads one `/proc/self/auxv` entry. `scratch` must be >= 4096 writable bytes. 0 if absent.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func procAuxvGet(scratch: UInt64, atType: UInt64): UInt64 {
    writeProcPath(scratch, 1i32)
    let fd = openReadOnly(scratch)
    if (fd < 0i32) {
        return 0u64
    }
    let buf = scratch + 64u64
    let r = sysRead(fd, ptrOf(buf), 4096u64 - 64u64)
    let _ = sysClose(fd)
    if (r.isErr()) {
        return 0u64
    }
    let n = r.valU64() / 16u64
    var i = 0u64
    while (i < n) {
        let t = rawReadU64(buf + i * 16u64)
        if (t == 0u64) {
            break
        }
        if (t == atType) {
            return rawReadU64(buf + i * 16u64 + 8u64)
        }
        i = i + 1u64
    }
    return 0u64
}

@When[os != "Linux" && env != "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func procAuxvGet(_: UInt64, _: UInt64): UInt64 {
    return 0u64
}

// Load bias of the main executable: `AT_PHDR - PT_PHDR.p_vaddr`, else `AT_ENTRY - e_entry`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfMainLoadBias(m: ElfMapping, scratch: UInt64): UInt64 {
    if (!elfIsValid64(m)) {
        return 0u64
    }
    let atPhdr = procAuxvGet(scratch, ELF_AT_PHDR)
    if (atPhdr != 0u64) {
        let phoff = rawReadU64(m.base + 32u64)
        let phentsize = readU16(m.base + 54u64)
        let phnum = readU16(m.base + 56u64)
        if (phentsize >= 56u64) {
            var i = 0u64
            while (i < phnum && elfRangeValid(phoff, (i + 1u64) * phentsize, m.size)) {
                let ph = m.base + phoff + i * phentsize
                if (rawReadU32(ph) == ELF_PT_PHDR) {
                    return atPhdr - rawReadU64(ph + 16u64)
                }
                i = i + 1u64
            }
        }
    }
    let atEntry = procAuxvGet(scratch, ELF_AT_ENTRY)
    return atEntry - elfEntry(m)
}

// Self-discovery of the main executable's metadata header ("cjmeta_header" section start).
// Returns 0 when the executable carries no Cangjie metadata.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfLocateMainMetadataHeader(scratch: UInt64): UInt64 {
    let m = elfMapSelfExe(scratch)
    if (!elfIsValid64(m)) {
        elfUnmap(m)
        return 0u64
    }
    // "cjmeta_header" = 13 bytes, staged in scratch+32.
    let nameAddr = scratch + 32u64
    rawWriteU64(nameAddr, 0x685f6174656d6a63u64)       // "cjmeta_h"
    rawWriteU64(nameAddr + 8u64, 0x0000007265646165u64) // "eader\0\0\0"
    let sec = elfFindSection(m, ptrOf(nameAddr), 13)
    var hdr = 0u64
    if (sec.found && sec.size >= CJ_HDR_SIZE_V2) {
        hdr = sec.addr + elfMainLoadBias(m, scratch)
        if (!cjHeaderIsValid(hdr)) {
            hdr = 0u64
        }
    }
    elfUnmap(m)
    return hdr
}

// Converts an ELF64 section header result into the common `ParsedImageSection`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func elfSectionToParsed(sec: ElfSection, bias: UInt64): ParsedImageSection {
    var out = ParsedImageSection()
    if (!sec.found) {
        return out
    }
    out.addr = sec.addr + bias
    out.size = sec.size
    out.fileOffset = sec.offset
    out.found = true
    return out
}

// Builds a format-agnostic `ParsedImageDesc` from a mapped ELF64 image and load bias.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfFillImageDesc(m: ElfMapping, bias: UInt64, scratch: UInt64): ParsedImageDesc {
    var d = ParsedImageDesc()
    if (!elfIsValid64(m)) {
        return d
    }
    d.format = IMAGE_FORMAT_ELF64
    d.imageBase = bias
    d.loadBias = bias
    d.entryAddr = elfEntry(m) + bias
    // "cjmeta_header"
    let nameAddr = scratch + 32u64
    rawWriteU64(nameAddr, 0x685f6174656d6a63u64)
    rawWriteU64(nameAddr + 8u64, 0x0000007265646165u64)
    let metaSec = elfSectionToParsed(elfFindSection(m, ptrOf(nameAddr), 13), bias)
    if (metaSec.found && metaSec.size >= CJ_HDR_SIZE_V2 && cjHeaderIsValid(metaSec.addr)) {
        d.metadataHeader = metaSec.addr
        d.metaBegin = metaSec.addr
        d.metaEnd = metaSec.addr + metaSec.size
    }
    // ".text"
    rawWriteU64(nameAddr, 0x000000747865742eu64)
    let textSec = elfSectionToParsed(elfFindSection(m, ptrOf(nameAddr), 5), bias)
    if (textSec.found) {
        d.codeBegin = textSec.addr
        d.codeEnd = textSec.addr + textSec.size
    }
    return d
}

const ELF_SHT_SYMTAB: UInt32 = 2u32
const ELF_SHT_DYNSYM: UInt32 = 11u32
const ELF_SYM64_BYTES: UInt64 = 24u64

// Zero-libc ELF64 symbol table lookup (`.dynsym` and `.symtab`) returning
// `st_value + bias` for the first defined symbol matching NUL-terminated `symName`, or 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func elfFindSymbolAddr(m: ElfMapping, bias: UInt64, symName: UInt64): UInt64 {
    if (!elfIsValid64(m) || symName == 0u64) {
        return 0u64
    }
    let shoff = rawReadU64(m.base + 40u64)
    let shentsize = readU16(m.base + 58u64)
    let shnum = readU16(m.base + 60u64)
    if (shoff == 0u64 || shentsize < 64u64 || !elfRangeValid(shoff, shnum * shentsize, m.size)) {
        return 0u64
    }
    var i = 0u64
    while (i < shnum) {
        let sh = m.base + shoff + i * shentsize
        let shType = rawReadU32(sh + 4u64)
        if (shType == ELF_SHT_DYNSYM || shType == ELF_SHT_SYMTAB) {
            let symOff = rawReadU64(sh + 24u64)
            let symSize = rawReadU64(sh + 32u64)
            let strIdx = UInt64(rawReadU32(sh + 40u64)) // sh_link
            let entSize = rawReadU64(sh + 56u64)
            let stride = if (entSize >= ELF_SYM64_BYTES) { entSize } else { ELF_SYM64_BYTES }
            if (strIdx < shnum && elfRangeValid(symOff, symSize, m.size)) {
                let strSh = m.base + shoff + strIdx * shentsize
                let strOff = rawReadU64(strSh + 24u64)
                let strSize = rawReadU64(strSh + 32u64)
                if (elfRangeValid(strOff, strSize, m.size)) {
                    var off = 0u64
                    while (stride <= symSize && off <= symSize - stride) {
                        let sym = m.base + symOff + off
                        let stName = UInt64(rawReadU32(sym))
                        let stShndx = readU16(sym + 6u64)
                        let stVal = rawReadU64(sym + 8u64)
                        if (stShndx != 0u64 && stName < strSize) {
                            if (elfCStrEqualsBounded(m.base + strOff + stName, strSize - stName, symName)) {
                                return stVal + bias
                            }
                        }
                        off = off + stride
                    }
                }
            }
        }
        i = i + 1u64
    }
    return 0u64
}

// The kernel supplies an in-memory ELF image at AT_SYSINFO_EHDR. Only use
// a zero-based executable PT_LOAD and the section table inside its mapped
// pages. A stripped or unfamiliar image simply leaves the syscall in use.
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func elfVdsoClockGettime(scratch: UInt64): UInt64 {
    var m = ElfMapping()
    m.base = procAuxvGet(scratch, 33u64) // AT_SYSINFO_EHDR
    if (m.base == 0u64) { return 0u64 }
    let page = procAuxvGet(scratch, 6u64) // AT_PAGESZ
    if (page < 4096u64 || (page & (page - 1u64)) != 0u64) { return 0u64 }
    m.size = page
    if (!elfIsValid64(m)) { return 0u64 }
    let ph = rawReadU64(m.base + 32u64)
    let stride = readU16(m.base + 54u64)
    let count = readU16(m.base + 56u64)
    if (stride != 56u64 || ph >= page || count * stride > page - ph) { return 0u64 }
    var i = 0u64
    while (i < count) {
        let p = m.base + ph + i * stride
        i += 1u64
        if (rawReadU32(p) != ELF_PT_LOAD || (rawReadU32(p + 4u64) & 1u32) == 0u32 ||
            rawReadU64(p + 8u64) != 0u64 || rawReadU64(p + 16u64) != 0u64) { continue }
        let size = rawReadU64(p + 32u64)
        if (size == 0u64 || size > (!0u64) - page) { continue }
        m.size = (size + page - 1u64) & !(page - 1u64)
        // x86-64 exports __vdso_clock_gettime, arm64 __kernel_clock_gettime.
        @When[arch == "x86_64"]
        var name: VArray<UInt8, $21> = [95,95,118,100,115,111,95,99,108,111,99,107,95,103,101,116,116,105,109,101,0]
        @When[arch == "aarch64"]
        var name: VArray<UInt8, $23> = [95,95,107,101,114,110,101,108,95,99,108,111,99,107,95,103,101,116,116,105,109,101,0]
        let sym = elfFindSymbolAddr(m, m.base, UInt64(unsafe { CPointer<UInt8>(inout name).toUIntNative() }))
        if (sym > m.base && sym - m.base < size) { return sym }
    }
    return 0u64
}
