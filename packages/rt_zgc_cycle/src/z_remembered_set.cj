// rt_zgc_cycle - ZRememberedSet: double-buffered field bitmap for old pages.
//
// Every 8-byte old-generation field owns two bits. Store barriers set the `current` bit;
// each young mark start flips the buffers and scans `previous` as young-marking roots.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZRememberedSet::flip                       zRememberedSet.cpp:36
//   ZRememberedSet::clear_previous             zRememberedSet.cpp:65
//   ZRememberedSet::set_current / at_current   zRememberedSet.inline.hpp:31-99
//   ZRemembered::remember                      zRemembered.inline.hpp:34
//   ZRemembered::scan_page_and_clear_remset    zRemembered.cpp:127
//   ZRemembered::scan_field                    zRemembered.cpp:578

package rt_zgc_cycle

import rt_mem.*
import rt_zgc.{zU64ToU64Ptr, Z_POINTER_REMEMBERED_MASK}

// -----------------------------------------------------------------------------
// Package-local atomics. On x86_64 each one is a single inline instruction, so the
// hot paths below stay leaf functions; other targets call the rt_mem primitives.
// asm without `nomem` is a compiler barrier: on x86_64 a plain load is an acquire
// load and a plain store is a release store.
// -----------------------------------------------------------------------------
@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    var out = 0u64
    unsafe { asm("mov {out}, [{ptr}]", out = out("reg") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    return atomicLoadAcquireU64(ptr)
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxExchangeU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    var old = value
    unsafe { asm("xchg [{ptr}], {old}", old = inout("reg") old, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxExchangeU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    return atomicExchangeU64(ptr, value)
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = expected
    unsafe { asm("lock cmpxchg [{ptr}], {desired}", old = inout("rax") old, desired = in("reg") desired, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return atomicCasValU64(ptr, expected, desired)
}

// Sets `mask` and returns the previous word. No locked access when it is already set.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxSetBits(ptr: CPointer<UInt64>, mask: UInt64): UInt64 {
    var old = zxLoadU64(ptr)
    while ((old & mask) != mask) {
        let seen = zxCasU64(ptr, old, old | mask)
        if (seen == old) { return old }
        old = seen
    }
    return old
}

// Atomically replaces bits under `mask` with `value` (`(value & !mask) == 0`).
// Skips the locked CAS when the target bits already match.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxReplaceBits(ptr: CPointer<UInt64>, mask: UInt64, value: UInt64): Unit {
    var old = zxLoadU64(ptr)
    while ((old & mask) != value) {
        let desired = (old & !mask) | value
        let seen = zxCasU64(ptr, old, desired)
        if (seen == old) { return }
        old = seen
    }
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCtz(value: UInt64): UInt64 {
    var out = 0u64
    unsafe { asm("rep bsf {out}, {value}", out = out("reg") out, value = in("reg") value, options(nostack, nomem, pure)) }
    return out
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCtz(value: UInt64): UInt64 {
    var out = 0u64
    unsafe {
        asm("rbit {out}, {value}\nclz {out}, {out}", out = out("reg") out,
            value = in("reg") value, options(nostack, nomem, pure))
    }
    return out
}

// Scalar bitmap ABI used by the native ZRememberedSet. The C++ object owns the
// allocation and dirty flags; Cangjie owns the atomic bit operations and scans.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveTest(map: CPointer<UInt64>, bits: UInt64, index: UInt64): UInt64 {
    if (index >= bits) { return 0u64 }
    return if (((zxLoadU64(unsafe { map + Int64(index >> 6u64) }) >> (index & 63u64)) & 1u64) != 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveSet(map: CPointer<UInt64>, bits: UInt64, index: UInt64): UInt64 {
    if (index >= bits) { return 0u64 }
    let mask = 1u64 << (index & 63u64)
    return if ((zxSetBits(unsafe { map + Int64(index >> 6u64) }, mask) & mask) == 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveClear(map: CPointer<UInt64>, bits: UInt64, index: UInt64): UInt64 {
    if (!map.isNull() && index < bits) {
        let mask = 1u64 << (index & 63u64)
        let _ = atomicFetchAndU64(unsafe { map + Int64(index >> 6u64) }, !mask)
        return 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveClearRange(map: CPointer<UInt64>, bits: UInt64,
    first: UInt64, last: UInt64): UInt64 {
    if (map.isNull() || first >= bits) { return 0u64 }
    let end = if (last < bits) { last } else { bits }
    if (first >= end) { return 1u64 }
    let firstWord = first >> 6u64
    let endWord = end >> 6u64
    // Bits to keep in the partial words at either end; whole words between them are stored.
    let keepLow = (1u64 << (first & 63u64)) - 1u64
    let keepHigh = !((1u64 << (end & 63u64)) - 1u64)
    if (firstWord == endWord) {
        let _ = atomicFetchAndU64(unsafe { map + Int64(firstWord) }, keepLow | keepHigh)
        return 1u64
    }
    var word = firstWord
    if (keepLow != 0u64) {
        let _ = atomicFetchAndU64(unsafe { map + Int64(word) }, keepLow)
        word = word + 1u64
    }
    while (word < endWord) {
        unsafe { map.write(Int64(word), 0u64) }
        word = word + 1u64
    }
    if ((end & 63u64) != 0u64) {
        let _ = atomicFetchAndU64(unsafe { map + Int64(endWord) }, keepHigh)
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveNext(map: CPointer<UInt64>, bits: UInt64, from: UInt64): UInt64 {
    if (map.isNull() || from >= bits) { return bits }
    var word = from >> 6u64
    let lastWord = (bits - 1u64) >> 6u64
    var value = zxLoadU64(unsafe { map + Int64(word) }) & (0xffffffffffffffffu64 << (from & 63u64))
    while (value == 0u64) {
        if (word == lastWord) { return bits }
        word = word + 1u64
        value = zxLoadU64(unsafe { map + Int64(word) })
    }
    let index = (word << 6u64) + zxCtz(value)
    return if (index < bits) { index } else { bits }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveCopyAndClear(current: CPointer<UInt64>, previous: CPointer<UInt64>,
    bits: UInt64): UInt64 {
    if (current.isNull() || previous.isNull()) { return 0u64 }
    let words = bits >> 6u64
    var word = 0u64
    while (word < words) {
        let slot = unsafe { current + Int64(word) }
        if (zxLoadU64(slot) != 0u64) {
            let value = zxExchangeU64(slot, 0u64)
            if (value != 0u64) {
                let _ = zxSetBits(unsafe { previous + Int64(word) }, value)
            }
        }
        word = word + 1u64
    }
    let tail = bits & 63u64
    if (tail != 0u64) {
        let live = (1u64 << tail) - 1u64
        let slot = unsafe { current + Int64(words) }
        if (zxLoadU64(slot) != 0u64) {
            let old = zxExchangeU64(slot, 0u64)
            let value = old & live
            if (value != 0u64) { let _ = zxSetBits(unsafe { previous + Int64(words) }, value) }
            let padding = old & !live
            if (padding != 0u64) {
                let _ = atomicFetchOrU64(slot, padding)
            }
        }
    }
    return 1u64
}

// Sets bit (off / 8) of a side bitmap; true if this call set it.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitSet(map: UInt64, off: UInt64): Bool {
    let bit = 1u64 << ((off >> 3u64) & 63u64)
    let old = zxSetBits(zU64ToU64Ptr(map + ((off >> 9u64) << 3u64)), bit)
    return (old & bit) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitClear(map: UInt64, off: UInt64): Unit {
    let bit = 1u64 << ((off >> 3u64) & 63u64)
    let _ = atomicFetchAndU64(zU64ToU64Ptr(map + ((off >> 9u64) << 3u64)), !bit)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitTest(map: UInt64, off: UInt64): Bool {
    return (zLdAcq(map + ((off >> 9u64) << 3u64)) & (1u64 << ((off >> 3u64) & 63u64))) != 0u64
}

// First set bit in [off, end) as a heap offset, or `end`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitNext(map: UInt64, off: UInt64, end: UInt64): UInt64 {
    var o = off
    while (o < end) {
        let word = zLdAcq(map + ((o >> 9u64) << 3u64)) >> ((o >> 3u64) & 63u64)
        if (word == 0u64) {
            o = ((o >> 9u64) + 1u64) << 9u64
        } else {
            o += zxCtz(word) << 3u64
            return if (o < end) { o } else { end }
        }
    }
    return end
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetCurrentMap(h: UInt64): UInt64 {
    return zLd(h + ZH_REMSET_0 + (zLdAcq(h + ZH_REMSET_CURRENT) << 3u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetPreviousMap(h: UInt64): UInt64 {
    return zLd(h + ZH_REMSET_0 + ((1u64 - zLdAcq(h + ZH_REMSET_CURRENT)) << 3u64))
}

// Records a field of an old page; fields of young pages need no tracking.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRemember(h: UInt64, slot: UInt64): Unit {
    if (zIsOldPage(zPageOf(h, slot))) {
        zRememberUnchecked(h, slot)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRememberUnchecked(h: UInt64, slot: UInt64): Unit {
    if (zBitSet(zRemsetCurrentMap(h), zOffsetOf(h, slot))) {
        zAdd(h + ZH_STAT_REMEMBERED, 1u64)
    }
}

// Swaps current and previous. Mark Start pause only.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetFlip(h: UInt64): Unit {
    zStRel(h + ZH_REMSET_CURRENT, 1u64 - zLd(h + ZH_REMSET_CURRENT))
}

// Scans and clears the previous bits of every old page, marking young targets.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetScan(h: UInt64): Unit {
    zDispatch(h, Z_JOB_REMSET)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRemsetWorker(h: UInt64, pair: UInt64): Unit {
    let previous = zRemsetPreviousMap(h)
    while (true) {
        let index = zClaimPage(h)
        if (index >= zLd(h + ZH_LIMIT)) { break }
        let d = zPageStartingAt(h, index)
        if (zIsOldPage(d)) { zRemsetScanPage(h, d, previous, pair) }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetScanPage(h: UInt64, d: UInt64, previous: UInt64, pair: UInt64): Unit {
    let end = zLdAcq(d + ZP_TOP)
    // Only this worker owns the page's previous bitmap. Mutators
    // publish to the current bitmap after the mark-start flip.
    var pos = previous + (zLd(d + ZP_START) >> 6u64)
    let limit = previous + (zAlign(end, 512u64) >> 6u64)
    var scanned = 0u64
    while (pos < limit) {
        var bits = zLd(pos)
        if (bits != 0u64) {
            zSt(pos, 0u64)
            let base = (pos - previous) << 6u64
            while (bits != 0u64) {
                let off = base + (zxCtz(bits) << 3u64)
                if (off >= end) { break }
                zScanRememberedField(h, zAddressOf(h, off), pair)
                scanned += 1u64
                bits = bits & (bits - 1u64)
            }
        }
        pos += 8u64
    }
    if (scanned != 0u64) { zAdd(h + ZH_STAT_REMSET_SCANNED, scanned) }
}

// Marks through one remembered field and keeps it remembered while its target is young.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zScanRememberedField(h: UInt64, slot: UInt64, pair: UInt64): Unit {
    let target = zMarkField(h, slot, pair)
    if (target != 0u64 && zIsYoungPage(zPageOf(h, target))) {
        zRememberUnchecked(h, slot)
    } else {
        // A dropped old-to-old edge must not look store-good when the
        // two alternating epochs wrap. Force its next store to enqueue.
        let raw = zLdAcq(slot)
        if (raw != 0u64) {
            let _ = zxCasU64(zU64ToU64Ptr(slot), raw, raw | Z_POINTER_REMEMBERED_MASK)
        }
    }
}

// Copies the current remset bits of a relocated old object between disjoint pages
// (concurrent relocation): OR-only into `dst` so concurrent mutator store-barrier bits
// on the winning to-space copy are never cleared; skips destination touches when 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetCopyObject(h: UInt64, from: UInt64, to: UInt64, bytes: UInt64): Unit {
    let map = zRemsetCurrentMap(h)
    var sBit = zOffsetOf(h, from) >> 3u64
    var dBit = zOffsetOf(h, to) >> 3u64
    var rem = (bytes + 7u64) >> 3u64
    if (rem == 0u64 || sBit == dBit) { return }
    while (rem != 0u64) {
        let dWord = dBit >> 6u64
        let dOff = dBit & 63u64
        let dRoom = 64u64 - dOff
        let chunk = if (rem < dRoom) { rem } else { dRoom }
        let chunkMask = 0xFFFF_FFFF_FFFF_FFFFu64 >> ((64u64 - chunk) & 63u64)

        let sWord = sBit >> 6u64
        let sOff = sBit & 63u64
        let sRoom = 64u64 - sOff
        let sLoPtr = zU64ToU64Ptr(map + (sWord << 3u64))
        let rawLo = zxLoadU64(sLoPtr)
        var bits = 0u64
        if (chunk <= sRoom) {
            bits = (rawLo >> sOff) & chunkMask
            if (bits != 0u64) {
                let _ = atomicFetchAndU64(sLoPtr, !(chunkMask << sOff))
                let _ = zxSetBits(zU64ToU64Ptr(map + (dWord << 3u64)), bits << dOff)
            }
        } else {
            let sHiPtr = zU64ToU64Ptr(map + ((sWord + 1u64) << 3u64))
            let rawHi = zxLoadU64(sHiPtr)
            bits = ((rawLo >> sOff) | (rawHi << (sRoom & 63u64))) & chunkMask
            if (bits != 0u64) {
                let loClear = 0xFFFF_FFFF_FFFF_FFFFu64 << sOff
                if ((rawLo & loClear) != 0u64) {
                    let _ = atomicFetchAndU64(sLoPtr, !loClear)
                }
                let hiClear = 0xFFFF_FFFF_FFFF_FFFFu64 >> ((64u64 - (chunk - sRoom)) & 63u64)
                if ((rawHi & hiClear) != 0u64) {
                    let _ = atomicFetchAndU64(sHiPtr, !hiClear)
                }
                let _ = zxSetBits(zU64ToU64Ptr(map + (dWord << 3u64)), bits << dOff)
            }
        }
        sBit = sBit + chunk
        dBit = dBit + chunk
        rem = rem - chunk
    }
}

// Moves the current bits of a relocated old object; `to` may overlap below `from`
// (in-place compaction). Overwrites `dst` bits (clearing stale dead-object bits)
// and clears `src` bits using 64-bit word shift/mask operations.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRemsetMoveObject(h: UInt64, from: UInt64, to: UInt64, bytes: UInt64): Unit {
    let map = zRemsetCurrentMap(h)
    var sBit = zOffsetOf(h, from) >> 3u64
    var dBit = zOffsetOf(h, to) >> 3u64
    var rem = (bytes + 7u64) >> 3u64
    if (rem == 0u64 || sBit == dBit) { return }
    while (rem != 0u64) {
        let dWord = dBit >> 6u64
        let dOff = dBit & 63u64
        let dRoom = 64u64 - dOff
        let chunk = if (rem < dRoom) { rem } else { dRoom }
        let chunkMask = 0xFFFF_FFFF_FFFF_FFFFu64 >> ((64u64 - chunk) & 63u64)

        let sWord = sBit >> 6u64
        let sOff = sBit & 63u64
        let sRoom = 64u64 - sOff
        let sLoPtr = zU64ToU64Ptr(map + (sWord << 3u64))
        let rawLo = zxLoadU64(sLoPtr)
        var bits = 0u64
        if (chunk <= sRoom) {
            bits = (rawLo >> sOff) & chunkMask
            if (bits != 0u64) {
                let _ = atomicFetchAndU64(sLoPtr, !(chunkMask << sOff))
            }
        } else {
            let sHiPtr = zU64ToU64Ptr(map + ((sWord + 1u64) << 3u64))
            let rawHi = zxLoadU64(sHiPtr)
            bits = ((rawLo >> sOff) | (rawHi << (sRoom & 63u64))) & chunkMask
            if (bits != 0u64) {
                let loClear = 0xFFFF_FFFF_FFFF_FFFFu64 << sOff
                if ((rawLo & loClear) != 0u64) {
                    let _ = atomicFetchAndU64(sLoPtr, !loClear)
                }
                let hiClear = 0xFFFF_FFFF_FFFF_FFFFu64 >> ((64u64 - (chunk - sRoom)) & 63u64)
                if ((rawHi & hiClear) != 0u64) {
                    let _ = atomicFetchAndU64(sHiPtr, !hiClear)
                }
            }
        }
        let dPtr = zU64ToU64Ptr(map + (dWord << 3u64))
        zxReplaceBits(dPtr, chunkMask << dOff, bits << dOff)

        sBit = sBit + chunk
        dBit = dBit + chunk
        rem = rem - chunk
    }
}

public struct ZRememberedSet {
    public let h: UInt64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
    }

    // `oldObj` selects the page check; `fieldAddr` is the recorded field.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remember(oldObj: UInt64, fieldAddr: UInt64): Bool {
        if (!zIsOldPage(zPageOf(h, oldObj))) {
            return false
        }
        zRememberUnchecked(h, fieldAddr)
        return true
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRemembered(fieldAddr: UInt64): Bool {
        return zBitTest(zRemsetCurrentMap(h), zOffsetOf(h, fieldAddr))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRememberedPrevious(fieldAddr: UInt64): Bool {
        return zBitTest(zRemsetPreviousMap(h), zOffsetOf(h, fieldAddr))
    }
}
