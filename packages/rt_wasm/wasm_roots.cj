// Pure-Cangjie Wasm32 Shadow Root Stack, Static/Internal Roots, JSPI Suspensions & Host Handles
// Direct port of runtime/src/wasm/{CjWasmHeap.h:27-76, CjWasmHeap.c:640-683,1000-1080,
// CjWasmJspi.c:101-200, CjWasmHandles.c}.
//
// Shadow Root Frame ABI (32-bit wasm32, CjWasmHeap.h:36-65):
//   struct CjwRootFrame {
//     +0: prev   : WasmPtr (UInt32)
//     +4: ranges : WasmPtr (UInt32, 0 or CjwFrameRanges*)
//     +8: nslots : UInt32
//     +12: slots[0..nslots) : WasmPtr (UInt32 each)
//   }
//   struct CjwFrameRanges {
//     +0: nranges : UInt32
//     +4: ranges[0..nranges) : { start: UInt32 @ +0, bytes: UInt32 @ +4 } (8 bytes each)
//   }
package rt_wasm

// ---- Shadow Root Frame ABI Offsets (CjWasmHeap.h:42-64) -----------------------
public const CJW_FRAME_PREV_OFFSET: UInt32 = 0u32
public const CJW_FRAME_RANGES_OFFSET: UInt32 = 4u32
public const CJW_FRAME_NSLOTS_OFFSET: UInt32 = 8u32
public const CJW_FRAME_SLOTS_OFFSET: UInt32 = 12u32
public const CJW_FRAMERANGES_COUNT_OFFSET: UInt32 = 0u32
public const CJW_FRAMERANGES_DATA_OFFSET: UInt32 = 4u32
public const CJW_FRAMERANGE_SIZE: UInt32 = 8u32

// ---- Global Shadow Root Top (__cj_root_top) -----------------------------------
public var g_cjRootTop: UInt32 = 0u32
public var g_inFlightException: UInt32 = 0u32

// ---- Static Root Table Registry (CjWasmHeap.c:110-112, 640-661) ---------------
@C
public struct CjwRootTable {
    public var entries: UInt32 = 0u32  // WasmPtr to array of WasmPtr slot addresses
    public var count: UInt32 = 0u32
}

public var g_rootTables: CPointer<CjwRootTable> = CPointer<CjwRootTable>()
public var g_ntables: UInt32 = 0u32
public var g_capTables: UInt32 = 0u32

// ---- Runtime-Internal Root Slots (CjWasmHeap.c:113-114, 663-683) --------------
public var g_internalRoots: CPointer<UInt32> = CPointer<UInt32>() // each entry is WasmPtr to a slot holding WasmPtr
public var g_ninternal: UInt32 = 0u32
public var g_capInternal: UInt32 = 0u32

// ---- JSPI Suspended Chains (CjWasmJspi.c:101-110, 193-200) --------------------
@C
public struct CjwJspiSuspension {
    public var next: CPointer<CjwJspiSuspension> = CPointer<CjwJspiSuspension>()
    public var rootTop: UInt32 = 0u32
    public var inFlightException: UInt32 = 0u32
}

public var g_suspendedList: CPointer<CjwJspiSuspension> = CPointer<CjwJspiSuspension>()

// ---- Host Handle Table (CjWasmHandles.c:6-149) --------------------------------
public const CJW_HANDLE_INDEX_BITS: UInt32 = 20u32
public const CJW_HANDLE_MAX_GEN: UInt16 = 4095u16
public const CJW_HANDLE_INVALID_IDX: UInt32 = 0xFFFFFFFFu32

@C
public struct CjwHandleSlot {
    public var object: UInt32 = 0u32
    public var nextFree: UInt32 = 0u32
    public var kind: UInt64 = 0u64
    public var gen: UInt16 = 0u16
    public var pad0: UInt16 = 0u16
    public var pad1: UInt32 = 0u32
}

public var g_handles: CPointer<CjwHandleSlot> = CPointer<CjwHandleSlot>()
public var g_handleUsed: UInt32 = 0u32
public var g_handleCap: UInt32 = 0u32
public var g_handleFreeHead: UInt32 = CJW_HANDLE_INVALID_IDX
public var g_handlesDisposed: UInt8 = 0u8

// ---- Reset & Cleanup ----------------------------------------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwRootsReset(): Unit {
    g_cjRootTop = 0u32
    g_inFlightException = 0u32
    g_rootTables = CPointer<CjwRootTable>()
    g_ntables = 0u32
    g_capTables = 0u32
    g_internalRoots = CPointer<UInt32>()
    g_ninternal = 0u32
    g_capInternal = 0u32
    g_suspendedList = CPointer<CjwJspiSuspension>()
    g_handles = CPointer<CjwHandleSlot>()
    g_handleUsed = 0u32
    g_handleCap = 0u32
    g_handleFreeHead = CJW_HANDLE_INVALID_IDX
    g_handlesDisposed = 0u8
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwRootsDestroy(): Unit {
    unsafe {
        if (!g_rootTables.isNull()) { free(CPointer<Unit>(g_rootTables)) }
        if (!g_internalRoots.isNull()) { free(CPointer<Unit>(g_internalRoots)) }
        if (!g_handles.isNull()) { free(CPointer<Unit>(g_handles)) }
        var s = g_suspendedList
        while (!s.isNull()) {
            let next = s.read(0).next
            free(CPointer<Unit>(s))
            s = next
        }
    }
    cjwRootsReset()
}

// ---- Static Root Table Registration (CjWasmHeap.c:640-661) --------------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_static_root_table_register(entries: UInt32, count: UInt32): Unit {
    if (count == 0u32) { return }
    if (entries == 0u32) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
        return
    }
    var i: UInt32 = 0u32
    while (i < count) {
        let slotAddr = wasmReadU32(entries + i * 4u32)
        if (slotAddr == 0u32 || !findChunk(slotAddr).isNull()) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        i += 1u32
    }
    unsafe {
        var t: UInt32 = 0u32
        while (t < g_ntables) {
            let tbl = g_rootTables.read(Int64(t))
            if (tbl.entries == entries && tbl.count == count) { return }
            t += 1u32
        }
        if (g_ntables == g_capTables) {
            let newCap = if (g_capTables != 0u32) { g_capTables * 2u32 } else { 16u32 }
            let buf = realloc(CPointer<Unit>(g_rootTables), UIntNative(newCap) * sizeOf<CjwRootTable>())
            if (buf.isNull()) {
                cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                return
            }
            g_rootTables = CPointer<CjwRootTable>(buf)
            g_capTables = newCap
        }
        var entry = CjwRootTable()
        entry.entries = entries
        entry.count = count
        g_rootTables.write(Int64(g_ntables), entry)
        g_ntables += 1u32
    }
}

// ---- Runtime-Internal Root Slots (CjWasmHeap.c:663-683) -----------------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_add_root(slotAddr: UInt32): Unit {
    unsafe {
        if (g_ninternal == g_capInternal) {
            let newCap = if (g_capInternal != 0u32) { g_capInternal * 2u32 } else { 16u32 }
            let buf = realloc(CPointer<Unit>(g_internalRoots), UIntNative(newCap) * sizeOf<UInt32>())
            if (buf.isNull()) {
                cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                return
            }
            g_internalRoots = CPointer<UInt32>(buf)
            g_capInternal = newCap
        }
        g_internalRoots.write(Int64(g_ninternal), slotAddr)
        g_ninternal += 1u32
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_remove_root(slotAddr: UInt32): Unit {
    unsafe {
        var i = g_ninternal
        while (i > 0u32) {
            if (g_internalRoots.read(Int64(i - 1u32)) == slotAddr) {
                g_ninternal -= 1u32
                g_internalRoots.write(Int64(i - 1u32), g_internalRoots.read(Int64(g_ninternal)))
                return
            }
            i -= 1u32
        }
    }
    cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
}

// ---- Shadow Root Frame Push/Pop Helpers (matches cj-wasm-roots IR lowering) ---
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwFramePush(frameAddr: UInt32, rangesAddr: UInt32, nslots: UInt32): Unit {
    wasmWriteU32(frameAddr + CJW_FRAME_PREV_OFFSET, g_cjRootTop)
    wasmWriteU32(frameAddr + CJW_FRAME_RANGES_OFFSET, rangesAddr)
    wasmWriteU32(frameAddr + CJW_FRAME_NSLOTS_OFFSET, nslots)
    g_cjRootTop = frameAddr
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwFrameSetSlot(frameAddr: UInt32, slotIdx: UInt32, valAddr: UInt32): Unit {
    wasmWriteU32(frameAddr + CJW_FRAME_SLOTS_OFFSET + slotIdx * 4u32, valAddr)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwFramePop(frameAddr: UInt32): Unit {
    g_cjRootTop = wasmReadU32(frameAddr + CJW_FRAME_PREV_OFFSET)
}

// ---- JSPI Suspended Stack Chain (CjWasmJspi.c:117-200) ------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwJspiEnterSuspend(): CPointer<CjwJspiSuspension> {
    unsafe {
        let rec = CPointer<CjwJspiSuspension>(calloc(1, sizeOf<CjwJspiSuspension>()))
        if (rec.isNull()) {
            cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
            return CPointer<CjwJspiSuspension>()
        }
        var s = CjwJspiSuspension()
        s.next = g_suspendedList
        s.rootTop = g_cjRootTop
        s.inFlightException = g_inFlightException
        rec.write(0, s)
        g_suspendedList = rec
        g_cjRootTop = 0u32
        g_inFlightException = 0u32
        return rec
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwJspiExitSuspend(rec: CPointer<CjwJspiSuspension>): Unit {
    unsafe {
        var prev = CPointer<CjwJspiSuspension>()
        var cur = g_suspendedList
        while (!cur.isNull() && cur.toUIntNative() != rec.toUIntNative()) {
            prev = cur
            cur = cur.read(0).next
        }
        if (cur.isNull()) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        let s = cur.read(0)
        if (prev.isNull()) {
            g_suspendedList = s.next
        } else {
            var pv = prev.read(0)
            pv.next = s.next
            prev.write(0, pv)
        }
        g_cjRootTop = s.rootTop
        if (g_inFlightException == 0u32) {
            g_inFlightException = s.inFlightException
        }
        free(CPointer<Unit>(rec))
    }
}

// ---- Export / Host Handles (CjWasmHandles.c:41-149) ---------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_handle_acquire(obj: UInt32, kind: UInt32): UInt32 {
    if (g_handlesDisposed != 0u8 || unsafe { cjw_heap_is_object(obj) } == 0i32) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
        return 0u32
    }
    unsafe {
        var index = g_handleFreeHead
        if (index != CJW_HANDLE_INVALID_IDX) {
            g_handleFreeHead = g_handles.read(Int64(index)).nextFree
        } else {
            if (g_handleUsed == g_handleCap) {
                let newCap = if (g_handleCap != 0u32) { g_handleCap * 2u32 } else { 64u32 }
                let buf = realloc(CPointer<Unit>(g_handles), UIntNative(newCap) * sizeOf<CjwHandleSlot>())
                if (buf.isNull()) {
                    cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                    return 0u32
                }
                g_handles = CPointer<CjwHandleSlot>(buf)
                g_handleCap = newCap
            }
            index = g_handleUsed
            g_handleUsed += 1u32
            var fresh = CjwHandleSlot()
            fresh.gen = 1u16
            g_handles.write(Int64(index), fresh)
        }
        var slot = g_handles.read(Int64(index))
        slot.kind = UInt64(kind)
        slot.object = obj
        g_handles.write(Int64(index), slot)
        return (UInt32(slot.gen) << CJW_HANDLE_INDEX_BITS) | index
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_handle_deref(handle: UInt32, kind: UInt32): UInt32 {
    let index = handle & ((1u32 << CJW_HANDLE_INDEX_BITS) - 1u32)
    let gen = UInt16(handle >> CJW_HANDLE_INDEX_BITS)
    if (index >= g_handleUsed) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
        return 0u32
    }
    unsafe {
        let slot = g_handles.read(Int64(index))
        if (slot.object == 0u32 || slot.gen != gen || slot.kind != UInt64(kind)) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return 0u32
        }
        return slot.object
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_handle_release(handle: UInt32, kind: UInt32): Unit {
    let index = handle & ((1u32 << CJW_HANDLE_INDEX_BITS) - 1u32)
    let gen = UInt16(handle >> CJW_HANDLE_INDEX_BITS)
    if (index >= g_handleUsed) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
        return
    }
    unsafe {
        var slot = g_handles.read(Int64(index))
        if (slot.object == 0u32 || slot.gen != gen || slot.kind != UInt64(kind)) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        slot.object = 0u32
        if (slot.gen < CJW_HANDLE_MAX_GEN) {
            slot.gen += 1u16
            slot.nextFree = g_handleFreeHead
            g_handleFreeHead = index
        }
        g_handles.write(Int64(index), slot)
    }
}

// ---- Shadow-Frame Conservative Word Resolution (CjWasmHeap.c:1000-1055) -------
// Maps any address inside [base, base + size] (including interior and I-SLACK one-past)
// back to the owning allocation unit start, ignoring free cells / tail padding.
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func markFrameWord(a: UInt32): Unit {
    let c = findChunk(a)
    if (c.isNull()) { return }
    unsafe {
        let blocks = c.read(0).blocks
        var b = blockOf(c, a)
        var blk = blocks.read(Int64(b))
        if (blk.kind == BK_LARGE_CONT) {
            b -= blk.run
            blk = blocks.read(Int64(b))
        }
        var start = blockAddr(c, b)
        if (blk.kind == BK_SMALL) {
            let cls = Int64(blk.cls)
            let cell = UInt32(g_classBytes.read(cls))
            let magic = g_classDivMagic.read(cls)
            // Exact reciprocal multiply matching CjWasmHeap.c:1011
            let k = ((a - start) * magic) >> 24
            if (k >= UInt32(g_classCells.read(cls))) { return }
            start += k * cell
        } else if (blk.kind != BK_LARGE_HEAD) {
            return
        }
        let g = granuleOf(c, start)
        if (testBit(c.read(0).allocBits, g)) {
            markRefInChunk(c, start, g)
        }
    }
}

// Walks a shadow root frame chain (CjWasmHeap.c:1021-1055)
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func markChain(top: UInt32): Unit {
    var frames: UInt32 = 0u32
    var f = top
    while (f != 0u32) {
        // I-FRAME integrity checks: frames live outside the managed heap and ascend strictly on stack.
        if (!findChunk(f).isNull()) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        frames += 1u32
        if (frames > (1u32 << 24)) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        let prev = wasmReadU32(f + CJW_FRAME_PREV_OFFSET)
        if (prev != 0u32 && prev <= f) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        let nslots = wasmReadU32(f + CJW_FRAME_NSLOTS_OFFSET)
        if (nslots > (1u32 << 20)) {
            cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
            return
        }
        var i: UInt32 = 0u32
        while (i < nslots) {
            markFrameWord(wasmReadU32(f + CJW_FRAME_SLOTS_OFFSET + i * 4u32))
            i += 1u32
        }
        let rangesAddr = wasmReadU32(f + CJW_FRAME_RANGES_OFFSET)
        if (rangesAddr != 0u32) {
            if (!findChunk(rangesAddr).isNull()) {
                cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
                return
            }
            let nranges = wasmReadU32(rangesAddr + CJW_FRAMERANGES_COUNT_OFFSET)
            if (nranges > (1u32 << 16)) {
                cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
                return
            }
            var k: UInt32 = 0u32
            while (k < nranges) {
                let rBase = rangesAddr + CJW_FRAMERANGES_DATA_OFFSET + k * CJW_FRAMERANGE_SIZE
                let start = wasmReadU32(rBase)
                let rbytes = wasmReadU32(rBase + 4u32)
                if (!findChunk(start).isNull()) {
                    cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
                    return
                }
                if (rbytes > (1u32 << 26)) {
                    cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
                    return
                }
                // Byte-by-byte window scan (CjWasmHeap.c:1045-1052) catches unaligned 4-byte refs.
                var endOff: UInt32 = 4u32
                while (endOff <= rbytes) {
                    let word = wasmReadU32Unaligned(start + endOff - 4u32)
                    if (word >= g_heapMinAddr && UInt64(word) < g_heapMaxAddr) {
                        markFrameWord(word)
                    }
                    endOff += 1u32
                }
                k += 1u32
            }
        }
        f = prev
    }
}

// Walks all root sources: active shadow stack, JSPI suspended stacks, host handles,
// static root tables, runtime-internal roots, and pending finalizer queue (CjWasmHeap.c:1062-1080).
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func markAllRoots(): Unit {
    markChain(g_cjRootTop)
    if (g_inFlightException != 0u32) {
        markRef(g_inFlightException)
    }
    unsafe {
        // JSPI suspended stacks
        var s = g_suspendedList
        while (!s.isNull()) {
            let sv = s.read(0)
            markChain(sv.rootTop)
            if (sv.inFlightException != 0u32) {
                markRef(sv.inFlightException)
            }
            s = sv.next
        }
        // Host / export handles
        var hi: UInt32 = 0u32
        while (hi < g_handleUsed) {
            let obj = g_handles.read(Int64(hi)).object
            if (obj != 0u32) { markRef(obj) }
            hi += 1u32
        }
        // Static root tables
        var t: UInt32 = 0u32
        while (t < g_ntables) {
            let tbl = g_rootTables.read(Int64(t))
            var i: UInt32 = 0u32
            while (i < tbl.count) {
                let slotAddr = wasmReadU32(tbl.entries + i * 4u32)
                markRef(wasmReadU32(slotAddr))
                i += 1u32
            }
            t += 1u32
        }
        // Runtime-internal root slots
        var r: UInt32 = 0u32
        while (r < g_ninternal) {
            let slotAddr = g_internalRoots.read(Int64(r))
            markRef(wasmReadU32(slotAddr))
            r += 1u32
        }
        // Pending finalizer queue & active draining object (roots until drained, CjWasmHeap.c:1076-1079, 1320)
        if (g_drainingObj != 0u32) {
            markRef(g_drainingObj)
        }
        var p = g_pendingHead
        while (p < g_npending) {
            markRef(g_pendingFinalizers.read(Int64(p)))
            p += 1u32
        }
    }
}
