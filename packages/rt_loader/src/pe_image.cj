// Layer 1c (`rt_loader`) — Zero-libc PE32+ / COFF Image Inspector & Loader (Windows x64).
//
// Purpose:
//   1. Pure-Cangjie PE32+ parser (DOS header `MZ`, PE signature `PE\0\0`, COFF FileHeader,
//      OptionalHeader64, SectionHeaders, COFF string table for long `/<offset>` section names)
//      for locating Cangjie metadata sections (`.header`, `cjmeta_header`, `.cjmetadata`,
//      `.cjsm`, `.cjmthd`, `.cjti`, `.cjfuncmap`, `.cjfuncmap3`, etc.) matching
//      `runtime/src/arch/x86_64_windows/Cjstart.S:48-138`.
//   2. RVA-adjusted section & data-directory lookup (both memory-mapped loaded HMODULE images
//      and raw on-disk PE file buffers), mirroring `elf_image.cj`'s zero-heap interface.
//   3. Direct PE image registration / unregistration with `image_registry.cj`.
//
// Zero heap allocation, zero libc, 100% `--freestanding`-clean and host-testable on Linux.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU64}
import rt_sys.*

// =============================================================================
// 1. PE32+ / COFF Format Constants (Microsoft PE/COFF Specification)
// =============================================================================

public const PE_DOS_MAGIC: UInt16 = 0x5A4Du16             // "MZ"
public const PE_DOS_HEADER_MIN_SIZE: UInt64 = 64u64
public const PE_DOS_OFF_LFANEW: UInt64 = 0x3Cu64

public const PE_NT_SIGNATURE: UInt32 = 0x00004550u32      // "PE\0\0"
public const PE_MACHINE_AMD64: UInt16 = 0x8664u16
public const PE_MACHINE_ARM64: UInt16 = 0xAA64u16
public const PE_OPT_MAGIC_PE32PLUS: UInt16 = 0x020Bu16

public const PE_COFF_HEADER_SIZE: UInt64 = 20u64
public const PE_OPT_HEADER64_MIN_SIZE: UInt64 = 112u64
public const PE_SECTION_HEADER_SIZE: UInt64 = 40u64
public const PE_COFF_SYMBOL_SIZE: UInt64 = 18u64

// Standard PE Data Directory indices (`OptionalHeader64.DataDirectory[]`)
public const PE_DIR_EXPORT: Int64 = 0
public const PE_DIR_IMPORT: Int64 = 1
public const PE_DIR_RESOURCE: Int64 = 2
public const PE_DIR_EXCEPTION: Int64 = 3                  // `.pdata` (`RUNTIME_FUNCTION` table)
public const PE_DIR_BASERELOC: Int64 = 5
public const PE_DIR_DEBUG: Int64 = 6
public const PE_DIR_TLS: Int64 = 9

public const PE_RUNTIME_FUNCTION_SIZE: UInt64 = 12u64

// COFF FileHeader offsets (relative to `ntOffset + 4`)
const PE_COFF_OFF_MACHINE: UInt64 = 0u64
const PE_COFF_OFF_NUM_SECTIONS: UInt64 = 2u64
const PE_COFF_OFF_PTR_SYMTAB: UInt64 = 8u64
const PE_COFF_OFF_NUM_SYMBOLS: UInt64 = 12u64
const PE_COFF_OFF_SIZE_OPT_HDR: UInt64 = 16u64

// OptionalHeader64 offsets (relative to `ntOffset + 24`)
const PE_OPT_OFF_MAGIC: UInt64 = 0u64
const PE_OPT_OFF_ENTRY_RVA: UInt64 = 16u64
const PE_OPT_OFF_IMAGE_BASE: UInt64 = 24u64
const PE_OPT_OFF_SIZE_OF_IMAGE: UInt64 = 56u64
const PE_OPT_OFF_SIZE_OF_HEADERS: UInt64 = 60u64
const PE_OPT_OFF_NUM_RVA_SIZES: UInt64 = 108u64
const PE_OPT_OFF_DATA_DIRS: UInt64 = 112u64

// SectionHeader offsets (relative to section header start)
const PE_SEC_OFF_NAME: UInt64 = 0u64
const PE_SEC_OFF_VSIZE: UInt64 = 8u64
const PE_SEC_OFF_VADDR: UInt64 = 12u64
const PE_SEC_OFF_RAW_SIZE: UInt64 = 16u64
const PE_SEC_OFF_RAW_PTR: UInt64 = 20u64
const PE_SEC_OFF_CHAR: UInt64 = 36u64

// =============================================================================
// 2. Value-Type PE Structures (Mirroring `ElfMapping` & `ElfSection`)
// =============================================================================

@C
public struct PeImage {
    public var base: UInt64 = 0u64
    public var size: UInt64 = 0u64
    public var isMemoryMapped: Bool = true
}

@C
public struct PeHeaderInfo {
    public var valid: Bool = false
    public var machine: UInt16 = 0u16
    public var numberOfSections: UInt16 = 0u16
    public var sizeOfOptionalHeader: UInt16 = 0u16
    public var _pad: UInt16 = 0u16
    public var imageBase: UInt64 = 0u64
    public var entryPointRva: UInt32 = 0u32
    public var sizeOfImage: UInt32 = 0u32
    public var sizeOfHeaders: UInt32 = 0u32
    public var numDataDirectories: UInt32 = 0u32
    public var sectionTableOffset: UInt64 = 0u64
    public var dataDirectoryOffset: UInt64 = 0u64
    public var symbolTableOffset: UInt64 = 0u64
    public var numberOfSymbols: UInt32 = 0u32
    public var _pad2: UInt32 = 0u32
}

@C
public struct PeSection {
    public var addr: UInt64 = 0u64           // RVA-adjusted VA (`base + virtualAddress`) or raw buffer addr
    public var size: UInt64 = 0u64           // Effective section byte length
    public var offset: UInt64 = 0u64         // File offset (`PointerToRawData`)
    public var virtualAddress: UInt32 = 0u32 // Section RVA
    public var virtualSize: UInt32 = 0u32    // In-memory VirtualSize
    public var rawSize: UInt32 = 0u32        // On-disk SizeOfRawData
    public var characteristics: UInt32 = 0u32
    public var found: Bool = false
}

@C
public struct PeDataDirectory {
    public var rva: UInt32 = 0u32
    public var size: UInt32 = 0u32
    public var addr: UInt64 = 0u64
    public var valid: Bool = false
}

// =============================================================================
// 3. Internal Little-Endian Helpers
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func peReadU16(addr: UInt64): UInt16 {
    let lo = UInt16(rawReadU8(addr))
    let hi = UInt16(rawReadU8(addr + 1u64))
    return lo | (hi << 8u16)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func pePtrOf(addr: UInt64): CPointer<UInt8> {
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

// Parses a decimal string-table offset from a COFF long section name `"/1234"`.
// Returns 0 on invalid syntax.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func peParseCoffStrOffset(secHdrAddr: UInt64): UInt64 {
    if (rawReadU8(secHdrAddr) != 47u8) { // '/'
        return 0u64
    }
    var acc = 0u64
    var digits = 0
    var i = 1u64
    while (i < 8u64) {
        let ch = rawReadU8(secHdrAddr + i)
        if (ch == 0u8) {
            break
        }
        if (ch < 48u8 || ch > 57u8) {
            return 0u64
        }
        acc = acc * 10u64 + UInt64(ch - 48u8)
        digits = digits + 1
        i = i + 1u64
    }
    if (digits == 0) {
        return 0u64
    }
    return acc
}

// =============================================================================
// 4. PE32+ Header Parsing & Validation
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func peImageFromMemory(base: UInt64, size: UInt64): PeImage {
    var img = PeImage()
    img.base = base
    img.size = size
    img.isMemoryMapped = true
    return img
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func peImageFromFileBuffer(base: UInt64, size: UInt64): PeImage {
    var img = PeImage()
    img.base = base
    img.size = size
    img.isMemoryMapped = false
    return img
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peParseHeader(img: PeImage): PeHeaderInfo {
    var info = PeHeaderInfo()
    if (img.base == 0u64 || img.size < PE_DOS_HEADER_MIN_SIZE) {
        return info
    }
    if (peReadU16(img.base) != PE_DOS_MAGIC) {
        return info
    }
    let eLfanew = UInt64(rawReadU32(img.base + PE_DOS_OFF_LFANEW))
    if (eLfanew < PE_DOS_HEADER_MIN_SIZE || eLfanew + 4u64 + PE_COFF_HEADER_SIZE > img.size) {
        return info
    }
    if (rawReadU32(img.base + eLfanew) != PE_NT_SIGNATURE) {
        return info
    }
    let coffOff = eLfanew + 4u64
    let machine = peReadU16(img.base + coffOff + PE_COFF_OFF_MACHINE)
    let numSections = peReadU16(img.base + coffOff + PE_COFF_OFF_NUM_SECTIONS)
    let ptrSymTab = UInt64(rawReadU32(img.base + coffOff + PE_COFF_OFF_PTR_SYMTAB))
    let numSymbols = rawReadU32(img.base + coffOff + PE_COFF_OFF_NUM_SYMBOLS)
    let sizeOptHdr = peReadU16(img.base + coffOff + PE_COFF_OFF_SIZE_OPT_HDR)

    let optOff = coffOff + PE_COFF_HEADER_SIZE
    if (UInt64(sizeOptHdr) < PE_OPT_HEADER64_MIN_SIZE || optOff + UInt64(sizeOptHdr) > img.size) {
        return info
    }
    if (peReadU16(img.base + optOff + PE_OPT_OFF_MAGIC) != PE_OPT_MAGIC_PE32PLUS) {
        return info
    }
    let secTableOff = optOff + UInt64(sizeOptHdr)
    let secTableBytes = UInt64(numSections) * PE_SECTION_HEADER_SIZE
    if (secTableOff + secTableBytes > img.size) {
        return info
    }
    let numRvaSizes = rawReadU32(img.base + optOff + PE_OPT_OFF_NUM_RVA_SIZES)
    let availDirBytes = UInt64(sizeOptHdr) - PE_OPT_OFF_DATA_DIRS
    let maxDirs = UInt32(availDirBytes / 8u64)
    let cappedDirs = if (numRvaSizes < maxDirs) { numRvaSizes } else { maxDirs }

    info.valid = true
    info.machine = machine
    info.numberOfSections = numSections
    info.sizeOfOptionalHeader = sizeOptHdr
    info.imageBase = rawReadU64(img.base + optOff + PE_OPT_OFF_IMAGE_BASE)
    info.entryPointRva = rawReadU32(img.base + optOff + PE_OPT_OFF_ENTRY_RVA)
    info.sizeOfImage = rawReadU32(img.base + optOff + PE_OPT_OFF_SIZE_OF_IMAGE)
    info.sizeOfHeaders = rawReadU32(img.base + optOff + PE_OPT_OFF_SIZE_OF_HEADERS)
    info.numDataDirectories = cappedDirs
    info.sectionTableOffset = secTableOff
    info.dataDirectoryOffset = optOff + PE_OPT_OFF_DATA_DIRS
    info.symbolTableOffset = ptrSymTab
    info.numberOfSymbols = numSymbols
    return info
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peIsValid64(img: PeImage): Bool {
    return peParseHeader(img).valid
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peEntry(img: PeImage): UInt64 {
    let hdr = peParseHeader(img)
    if (!hdr.valid) {
        return 0u64
    }
    if (img.isMemoryMapped) {
        return img.base + UInt64(hdr.entryPointRva)
    }
    return hdr.imageBase + UInt64(hdr.entryPointRva)
}

// Converts an RVA to a live pointer inside `img`:
// - Memory-mapped image: `img.base + rva` (bounds-checked against `img.size` / `sizeOfImage`)
// - Raw PE file buffer:  maps through matching section's `PointerToRawData + (rva - VirtualAddress)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peRvaToAddr(img: PeImage, rva: UInt32): UInt64 {
    let hdr = peParseHeader(img)
    if (!hdr.valid) {
        return 0u64
    }
    let rva64 = UInt64(rva)
    if (img.isMemoryMapped) {
        if (rva64 >= img.size || (hdr.sizeOfImage != 0u32 && rva64 >= UInt64(hdr.sizeOfImage))) {
            return 0u64
        }
        return img.base + rva64
    }
    if (rva64 < UInt64(hdr.sizeOfHeaders) && rva64 < img.size) {
        return img.base + rva64
    }
    var i = 0u64
    let n = UInt64(hdr.numberOfSections)
    while (i < n) {
        let sh = img.base + hdr.sectionTableOffset + i * PE_SECTION_HEADER_SIZE
        let vaddr = UInt64(rawReadU32(sh + PE_SEC_OFF_VADDR))
        let vsize = UInt64(rawReadU32(sh + PE_SEC_OFF_VSIZE))
        let rawSize = UInt64(rawReadU32(sh + PE_SEC_OFF_RAW_SIZE))
        let rawPtr = UInt64(rawReadU32(sh + PE_SEC_OFF_RAW_PTR))
        let span = if (vsize > rawSize) { vsize } else { rawSize }
        if (rva64 >= vaddr && rva64 < vaddr + span) {
            let delta = rva64 - vaddr
            if (delta < rawSize && rawPtr + delta < img.size) {
                return img.base + rawPtr + delta
            }
            return 0u64
        }
        i = i + 1u64
    }
    return 0u64
}

// =============================================================================
// 5. Section & Data Directory Lookup
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func peMatchSectionName(img: PeImage, hdr: PeHeaderInfo, shAddr: UInt64,
    name: CPointer<UInt8>, nameLen: Int64): Bool {
    if (nameLen <= 0) {
        return false
    }
    // Check COFF string-table long name `"/<decimal>"` when present in raw image.
    let strOff = peParseCoffStrOffset(shAddr)
    if (!img.isMemoryMapped && strOff != 0u64 && hdr.symbolTableOffset != 0u64 && hdr.numberOfSymbols != 0u32) {
        let strTabOff = hdr.symbolTableOffset + UInt64(hdr.numberOfSymbols) * PE_COFF_SYMBOL_SIZE
        if (strTabOff + 4u64 <= img.size) {
            let strTabSize = UInt64(rawReadU32(img.base + strTabOff))
            let uNameLen = UInt64(nameLen)
            if (uNameLen < strTabSize && strOff < strTabSize - uNameLen && strTabOff + strOff + uNameLen < img.size) {
                let p = img.base + strTabOff + strOff
                var k: Int64 = 0
                while (k < nameLen) {
                    if (rawReadU8(p + UInt64(k)) != unsafe { name.read(k) }) {
                        return false
                    }
                    k = k + 1
                }
                return rawReadU8(p + UInt64(nameLen)) == 0u8
            }
        }
        return false
    }
    // Standard 8-byte NUL-padded inline COFF section name.
    if (nameLen > 8) {
        return false
    }
    var k: Int64 = 0
    while (k < nameLen) {
        if (rawReadU8(shAddr + UInt64(k)) != unsafe { name.read(k) }) {
            return false
        }
        k = k + 1
    }
    if (nameLen < 8 && rawReadU8(shAddr + UInt64(nameLen)) != 0u8) {
        return false
    }
    return true
}

// Finds a PE section by exact name (`name` = `nameLen` bytes, no NUL required).
// Supports both 8-byte inline COFF names (e.g. `.header`, `.cjsm`, `.cjti`) and
// COFF string-table long names (e.g. `.cjmetadata`, `cjmeta_header`, `.cjfuncmap3`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peFindSection(img: PeImage, name: CPointer<UInt8>, nameLen: Int64): PeSection {
    var res = PeSection()
    let hdr = peParseHeader(img)
    if (!hdr.valid) {
        return res
    }
    var i = 0u64
    let n = UInt64(hdr.numberOfSections)
    while (i < n) {
        let sh = img.base + hdr.sectionTableOffset + i * PE_SECTION_HEADER_SIZE
        if (peMatchSectionName(img, hdr, sh, name, nameLen)) {
            let vsize = rawReadU32(sh + PE_SEC_OFF_VSIZE)
            let vaddr = rawReadU32(sh + PE_SEC_OFF_VADDR)
            let rawSize = rawReadU32(sh + PE_SEC_OFF_RAW_SIZE)
            let rawPtr = rawReadU32(sh + PE_SEC_OFF_RAW_PTR)
            let chars = rawReadU32(sh + PE_SEC_OFF_CHAR)
            var effSize = if (vsize != 0u32) { UInt64(vsize) } else { UInt64(rawSize) }
            if (!img.isMemoryMapped && effSize > UInt64(rawSize)) {
                effSize = UInt64(rawSize)
            }

            res.virtualAddress = vaddr
            res.virtualSize = vsize
            res.rawSize = rawSize
            res.offset = UInt64(rawPtr)
            res.characteristics = chars
            res.size = effSize

            if (img.isMemoryMapped) {
                if (UInt64(vaddr) + effSize <= img.size) {
                    res.addr = img.base + UInt64(vaddr)
                    res.found = true
                }
            } else {
                if (UInt64(rawPtr) + UInt64(rawSize) <= img.size) {
                    res.addr = img.base + UInt64(rawPtr)
                    res.found = true
                }
            }
            return res
        }
        i = i + 1u64
    }
    return res
}

// Reads a PE OptionalHeader64 DataDirectory entry (e.g. `PE_DIR_EXCEPTION` for `.pdata`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peGetDataDirectory(img: PeImage, dirIndex: Int64): PeDataDirectory {
    var dd = PeDataDirectory()
    let hdr = peParseHeader(img)
    if (!hdr.valid || dirIndex < 0 || UInt64(dirIndex) >= UInt64(hdr.numDataDirectories)) {
        return dd
    }
    let off = hdr.dataDirectoryOffset + UInt64(dirIndex) * 8u64
    let rva = rawReadU32(img.base + off)
    let sz = rawReadU32(img.base + off + 4u64)
    if (rva == 0u32 || sz == 0u32) {
        return dd
    }
    let resolved = peRvaToAddr(img, rva)
    if (resolved == 0u64) {
        return dd
    }
    dd.rva = rva
    dd.size = sz
    dd.addr = resolved
    dd.valid = true
    return dd
}

// =============================================================================
// 6. Cangjie Metadata Discovery & Image Registration
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func peTryMetadataSection(img: PeImage, nameBuf: UInt64, nameLen: Int64): UInt64 {
    let sec = peFindSection(img, pePtrOf(nameBuf), nameLen)
    if (sec.found && sec.size >= CJ_HDR_SIZE_V2 && cjHeaderIsValid(sec.addr)) {
        return sec.addr
    }
    return 0u64
}

// Locates the `CJFileHeaderV2` metadata header inside a PE32+ image.
// Checks canonical COFF section `.header` (from `arch/x86_64_windows/Cjstart.S`),
// then `cjmeta_header`, then `.cjmetadata` / `.cjrtmeta`.
// `scratch` must be >= 32 writable bytes (zero heap).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peLocateMetadataHeader(img: PeImage, scratch: UInt64): UInt64 {
    if (!peIsValid64(img) || scratch == 0u64) {
        return 0u64
    }
    // 1. ".header" (7 bytes) — Windows COFF `Cjstart.S:80`
    rawWriteU64(scratch, 0x007265646165682eu64) // ".header\0"
    let h1 = peTryMetadataSection(img, scratch, 7)
    if (h1 != 0u64) { return h1 }

    // 2. "cjmeta_header" (13 bytes) — unified ELF/COFF long section name
    rawWriteU64(scratch, 0x685f6174656d6a63u64)       // "cjmeta_h"
    rawWriteU64(scratch + 8u64, 0x0000007265646165u64) // "eader\0\0\0"
    let h2 = peTryMetadataSection(img, scratch, 13)
    if (h2 != 0u64) { return h2 }

    // 3. ".cjmetadata" (11 bytes) — COFF long section alias
    rawWriteU64(scratch, 0x6174656d6a632eu64 | (0x64u64 << 56u64)) // ".cjmetad"
    rawWriteU64(scratch + 8u64, 0x0000000000617461u64)             // "ata\0\0\0\0\0"
    let h3 = peTryMetadataSection(img, scratch, 11)
    if (h3 != 0u64) { return h3 }

    // 4. ".cjrt" (5 bytes) — compact COFF alias
    rawWriteU64(scratch, 0x00000074726a632eu64) // ".cjrt\0\0\0"
    return peTryMetadataSection(img, scratch, 5)
}

// Registers a PE32+ image's Cangjie metadata header into `image_registry.cj`.
// Returns registry slot index (>= 0) or negative `LOADER_ERR_*` code.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peRegisterImage(img: PeImage, scratch: UInt64): Int64 {
    let hdr = peLocateMetadataHeader(img, scratch)
    if (hdr == 0u64) {
        return LOADER_ERR_BAD_HEADER
    }
    return loaderRegisterImage(hdr)
}

// Unregisters a PE32+ image's Cangjie metadata header from `image_registry.cj`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peUnregisterImage(img: PeImage, scratch: UInt64): Bool {
    let hdr = peLocateMetadataHeader(img, scratch)
    if (hdr == 0u64) {
        return false
    }
    return loaderUnregisterImage(hdr)
}

// =============================================================================
// 7. Windows Live Self-Image & Loaded-Module Discovery
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peImageFromHModule(hModule: UInt64): PeImage {
    var img = PeImage()
    if (hModule == 0u64) {
        return img
    }
    // Bootstrap header probe with 4 KiB minimum header window to read `SizeOfImage`.
    let probe = peImageFromMemory(hModule, 4096u64)
    let hdr = peParseHeader(probe)
    if (!hdr.valid || hdr.sizeOfImage == 0u32) {
        return img
    }
    return peImageFromMemory(hModule, UInt64(hdr.sizeOfImage))
}

// Mirrors `elfLocateMainMetadataHeader(scratch)` on Windows x64 via `GetModuleHandleA(NULL)`.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peLocateMainMetadataHeader(scratch: UInt64): UInt64 {
    let hMod = sysWinGetModuleHandle(CPointer<UInt8>())
    if (hMod == 0u64) {
        return 0u64
    }
    let img = peImageFromHModule(hMod)
    return peLocateMetadataHeader(img, scratch)
}

// Enumerates all loaded PE modules in the current Windows process and registers
// every module that carries a valid `CJFileHeaderV2` metadata section.
// Returns the count of newly or already registered Cangjie modules.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func peRegisterLoadedModules(handleBuf: CPointer<UInt64>, maxHandles: UInt32, scratch: UInt64): Int64 {
    let count = sysWinEnumModules(handleBuf, maxHandles)
    var registered: Int64 = 0
    var i: UInt32 = 0u32
    while (i < count) {
        let hMod = unsafe { handleBuf.read(Int64(i)) }
        if (hMod != 0u64) {
            let img = peImageFromHModule(hMod)
            if (img.base != 0u64) {
                let slot = peRegisterImage(img, scratch)
                if (slot >= 0) {
                    registered = registered + 1
                }
            }
        }
        i = i + 1u32
    }
    return registered
}
