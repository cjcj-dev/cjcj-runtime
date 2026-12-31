// Layer 3c (`rt_eh`) — expansion of back-references (`Y<base62>_`) in compressed Cangjie symbols.
//
// C++ anchor: `Demangler/DeCompression.cpp` (`DeCompression<T>`). Parameters named `mp` / `cp` are
// addresses of cells holding a string / a count: they stand in for the C++ `T&` / `size_t&`.
// `treeIdMap` is a growable array of `(start, length)` pairs at `DM_TB`.

package rt_eh

import rt_mem.{rawReadU64, rawWriteU64, rawMemCopy}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dcTreeAddr(cx: UInt64, i: UInt64): UInt64 {
    return cx + hg(cx, DM_TB) + i * 16u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcTreeStr(cx: UInt64, s: UInt64, i: UInt64): UInt64 {
    let e = dcTreeAddr(cx, i)
    return dmSub(s, rawReadU64(e), rawReadU64(e + 8u64))
}

// `HasDuplicates`: does an entry other than `skip` spell the same text as `cur`?
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcHasDup(cx: UInt64, s: UInt64, cur: UInt64, skip: UInt64): Bool {
    let n = hg(cx, DM_TN)
    var i = 0u64
    while (i < n) {
        if (i != skip) {
            let e = dcTreeStr(cx, s, i)
            if (dmLen(e) != 0u64 && dmEq(cx, e, cur)) {
                return true
            }
        }
        i = i + 1u64
    }
    return false
}

// `TreeIdMapPushBack`; returns 1 when the entry was added.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcPush(cx: UInt64, s: UInt64, start: UInt64, len: UInt64): UInt64 {
    if (len != 0u64 && dcHasDup(cx, s, dmSub(s, start, len), DM_NPOS)) {
        return 0u64
    }
    let n = hg(cx, DM_TN)
    if (n == hg(cx, DM_TC)) {
        let cap = if (n == 0u64) { 64u64 } else { n * 2u64 }
        let off = dmAlloc(cx, cap * 16u64)
        if (off == 0u64) {
            return 0u64
        }
        if (n != 0u64) {
            rawMemCopy(cx + off, dcTreeAddr(cx, 0u64), n * 16u64)
        }
        hs(cx, DM_TB, off)
        hs(cx, DM_TC, cap)
    }
    let e = dcTreeAddr(cx, n)
    rawWriteU64(e, start)
    rawWriteU64(e + 8u64, len)
    hs(cx, DM_TN, n + 1u64)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcPushCount(cx: UInt64, s: UInt64, start: UInt64, len: UInt64, cp: UInt64): Unit {
    rawWriteU64(cp, rawReadU64(cp) + dcPush(cx, s, start, len))
}

// `TreeIdMapPop`. Stops on exhaustion, when `cp` may be the shared fallback cell.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcPop(cx: UInt64, cp: UInt64, to: UInt64): Unit {
    while (rawReadU64(cp) > to && hg(cx, DM_OVF) == 0u64) {
        let n = hg(cx, DM_TN)
        if (n != 0u64) {
            hs(cx, DM_TN, n - 1u64)
        }
        rawWriteU64(cp, rawReadU64(cp) - 1u64)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcPopIfRec(cx: UInt64, cp: UInt64, to: UInt64): Unit {
    if (hg(cx, DM_REC) != 0u64) {
        dcPop(cx, cp, to)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcSetLen(cx: UInt64, id: UInt64, len: UInt64): Unit {
    if (id < hg(cx, DM_TN)) {
        rawWriteU64(dcTreeAddr(cx, id) + 8u64, len)
    }
}

// `TreeIdMapAssign` + `TreeIdMapErase`. `copyP` holds the text as it was before the entity was scanned.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcAssign(cx: UInt64, mp: UInt64, copyP: UInt64, id: UInt64, cp: UInt64, idx: UInt64, next: UInt64): Unit {
    dcSetLen(cx, id, next - idx)
    let n = hg(cx, DM_TN)
    if (id >= n) {
        return
    }
    let s = rawReadU64(mp)
    if (dcHasDup(cx, s, dcTreeStr(cx, s, id), id)) {
        var i = id
        while (i + 1u64 < n) {
            let from = dcTreeAddr(cx, i + 1u64)
            rawWriteU64(dcTreeAddr(cx, i), rawReadU64(from))
            rawWriteU64(dcTreeAddr(cx, i) + 8u64, rawReadU64(from + 8u64))
            i = i + 1u64
        }
        hs(cx, DM_TN, n - 1u64)
        dcExpandRange(cx, copyP, idx, dmLen(rawReadU64(copyP)))
        rawWriteU64(cp, rawReadU64(cp) - 1u64)
        rawWriteU64(mp, rawReadU64(copyP))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dcIsAlnum(ch: UInt8): Bool {
    return dmBase62(ch) < 62u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcNumber(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    var i = idx
    while (dcIsAlnum(dmAt(cx, s, i))) {
        i = i + 1u64
    }
    return if (dmAt(cx, s, i) == b'_') { i + 1u64 } else { idx }
}

// `GetNumber`: decodes `<base62>_`; `DM_NPOS` for an invalid digit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcGetNumber(cx: UInt64, s: UInt64): UInt64 {
    let n = dmLen(s)
    if (n <= 1u64) {
        return 0u64
    }
    var v = 0u64
    var i = 0u64
    while (i < n - 1u64) {
        let d = dmBase62(dmAt(cx, s, i))
        if (d == 62u64) {
            return DM_NPOS
        }
        if (v > (DM_NPOS - 62u64) / 62u64) {
            return DM_NPOS
        }
        v = v * 62u64 + d
        i = i + 1u64
    }
    return v + 1u64
}

// Replaces the back-reference `[idx, cur)` in `*mp` by tree entry `id`; returns the inserted length.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcSplice(cx: UInt64, mp: UInt64, idx: UInt64, cur: UInt64, id: UInt64): UInt64 {
    let s = rawReadU64(mp)
    let text = dcTreeStr(cx, s, id)
    rawWriteU64(mp, dmCat3(cx, dmSub(s, 0u64, idx), text, dmFrom(s, cur)))
    return rawReadU64(dcTreeAddr(cx, id) + 8u64)
}

// `UpdateCompressedName(T&, idx)`: returns the number of expansions, final index in `DM_OUTIDX`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcExpandAt(cx: UInt64, mp: UInt64, start: UInt64): UInt64 {
    var change = 0u64
    var idx = start
    while (dmAt(cx, rawReadU64(mp), idx) == b'Y' && hg(cx, DM_TN) != 0u64) {
        let s = rawReadU64(mp)
        let cur = dcNumber(cx, s, idx + 1u64)
        if (cur == idx + 1u64) {
            break
        }
        let id = dcGetNumber(cx, dmSub(s, idx + 1u64, cur - idx - 1u64))
        if (id >= hg(cx, DM_TN) || rawReadU64(dcTreeAddr(cx, id) + 8u64) == 0u64) {
            break
        }
        idx = idx + dcSplice(cx, mp, idx, cur, id)
        change = change + 1u64
    }
    hs(cx, DM_OUTIDX, idx)
    return change
}

// `UpdateCompressedName(T&, sid, eid)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcExpandRange(cx: UInt64, mp: UInt64, sid: UInt64, eid: UInt64): Unit {
    var idx = sid
    var end = eid
    while (idx < end) {
        let s = rawReadU64(mp)
        if (dmAt(cx, s, idx) != b'Y' || hg(cx, DM_TN) == 0u64 || idx + 1u64 >= dmLen(s)) {
            idx = idx + 1u64
            continue
        }
        let cur = dcNumber(cx, s, idx + 1u64)
        if (cur == idx + 1u64) {
            idx = idx + 1u64
            continue
        }
        let id = dcGetNumber(cx, dmSub(s, idx + 1u64, cur - idx - 1u64))
        if (id >= hg(cx, DM_TN)) {
            return
        }
        if (rawReadU64(dcTreeAddr(cx, id) + 8u64) == 0u64) {
            idx = idx + 1u64
            continue
        }
        idx = idx + dcSplice(cx, mp, idx, cur, id)
        end = dmLen(rawReadU64(mp))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcIsOperator(cx: UInt64, s: UInt64, idx: UInt64): Bool {
    return dmLen(dmOperator(cx, s, idx)) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcIsProp(cx: UInt64, s: UInt64, idx: UInt64): Bool {
    let b = dmAt(cx, s, idx + 1u64)
    return dmAt(cx, s, idx) == b'p' && (b == b's' || b == b'g')
}

// `ForwardName`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcName(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    let end = dmLen(s)
    if (idx >= end) {
        return idx
    }
    if (dcIsOperator(cx, s, idx) || dcIsProp(cx, s, idx)) {
        return idx + 2u64
    }
    if (dmAt(cx, s, idx) == b'0') {
        return idx + 1u64
    }
    var pos = idx
    var length = 0u64
    while (pos < end && dmIsDigit(dmAt(cx, s, pos))) {
        let digit = UInt64(dmAt(cx, s, pos)) - 48u64
        pos = pos + 1u64
        let remaining = end - pos
        if (digit > remaining || length > (remaining - digit) / 10u64) {
            return idx
        }
        length = length * 10u64 + digit
    }
    return pos + length
}

// `ForwardFileNameNumber`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcFileNumber(cx: UInt64, s: UInt64, idx: UInt64): UInt64 {
    var cur = idx
    while (true) {
        if (cur >= dmLen(s)) {
            return idx
        }
        if (dmAt(cx, s, cur) == b'$') {
            return cur + 1u64
        }
        if (cur + 1u64 - idx == 13u64) {
            break
        }
        cur = cur + 1u64
    }
    var i = idx
    while (i <= cur) {
        if (!dcIsAlnum(dmAt(cx, s, i))) {
            return idx
        }
        i = i + 1u64
    }
    return cur + 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcPackage(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let s = rawReadU64(mp)
    let rec = hg(cx, DM_REC) != 0u64
    var cur = if (dmLen(dmStdPkg(cx, s, idx)) != 0u64) { idx + 2u64 } else { dcName(cx, s, idx) }
    if (rec && cur != idx) {
        dcPushCount(cx, s, idx, cur - idx, cp)
    }
    if (dmAt(cx, s, cur) == b'U') {
        let fid = dcFileNumber(cx, s, cur + 1u64)
        if (rec && fid != cur + 1u64) {
            dcPushCount(cx, s, cur, fid - cur, cp)
        }
        cur = fid
    }
    return cur
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcTypes(cx: UInt64, mp: UInt64, cp: UInt64, start: UInt64): UInt64 {
    var idx = start
    while (idx < dmLen(rawReadU64(mp)) && dmAt(cx, rawReadU64(mp), idx) != b'E') {
        let cur = dcType(cx, mp, cp, idx)
        if (cur == idx) {
            return cur
        }
        idx = cur
    }
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcClassType(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let saved = rawReadU64(cp)
    if (idx + 2u64 >= dmLen(rawReadU64(mp)) || dmAt(cx, rawReadU64(mp), idx + 1u64) != b'N') {
        return idx
    }
    let _ = dcExpandAt(cx, mp, idx + 2u64)
    let fid = dcPackage(cx, mp, cp, idx + 2u64)
    let _ = dcExpandAt(cx, mp, fid)
    let cur = dcName(cx, rawReadU64(mp), fid)
    if (hg(cx, DM_REC) != 0u64 && cur != fid) {
        dcPushCount(cx, rawReadU64(mp), fid, cur - fid, cp)
    }
    let ch = dmAt(cx, rawReadU64(mp), cur)
    if (ch == b'I') {
        let inner = rawReadU64(cp)
        let end = dcTypes(cx, mp, cp, cur + 1u64)
        if (dmAt(cx, rawReadU64(mp), end) == b'E') {
            return end + 1u64
        }
        dcPopIfRec(cx, cp, inner)
    } else if (ch == b'E') {
        return cur + 1u64
    }
    dcPopIfRec(cx, cp, saved)
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcFunctionType(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let saved = rawReadU64(cp)
    let ret = dcType(cx, mp, cp, idx + 2u64)
    let cur = dcTypes(cx, mp, cp, ret)
    if (dmAt(cx, rawReadU64(mp), cur) == b'E') {
        return cur + 1u64
    }
    dcPopIfRec(cx, cp, saved)
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcTupleType(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let s = rawReadU64(mp)
    let cur = dcNumber(cx, s, idx + 1u64)
    if (cur == idx + 1u64 || cur >= dmLen(s)) {
        return idx
    }
    let saved = rawReadU64(cp)
    var left = dcGetNumber(cx, dmSub(s, idx + 1u64, cur - idx - 1u64))
    var end = cur
    while (end < dmLen(rawReadU64(mp)) && dmAt(cx, rawReadU64(mp), end) != b'E' && left != 0u64) {
        let next = dcType(cx, mp, cp, end)
        if (next == end) {
            break
        }
        end = next
        left = left - 1u64
    }
    if (cur != end && dmAt(cx, rawReadU64(mp), end) == b'E') {
        return end + 1u64
    }
    dcPopIfRec(cx, cp, saved)
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcArrayType(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let saved = rawReadU64(cp)
    if (idx + 1u64 < dmLen(rawReadU64(mp))) {
        let cur = dcNumber(cx, rawReadU64(mp), idx + 1u64)
        if (cur < dmLen(rawReadU64(mp))) {
            let end = dcType(cx, mp, cp, cur)
            if (end != cur) {
                return end
            }
        }
    }
    dcPopIfRec(cx, cp, saved)
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dcIsPrimitiveType(ch: UInt8): Bool {
    // "nucbfdasilqhtjmrDv"
    return ch == b'n' || ch == b'u' || ch == b'c' || ch == b'b' || ch == b'f' || ch == b'd' || ch == b'a' ||
        ch == b's' || ch == b'i' || ch == b'l' || ch == b'q' || ch == b'h' || ch == b't' || ch == b'j' ||
        ch == b'm' || ch == b'r' || ch == b'D' || ch == b'v'
}

// `ForwardType`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcType(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64): UInt64 {
    let s = rawReadU64(mp)
    if (idx >= dmLen(s) || hg(cx, DM_OVF) != 0u64) {
        return idx
    }
    let ch = dmAt(cx, s, idx)
    let saved = rawReadU64(cp)
    let id = hg(cx, DM_TN)
    let rec = hg(cx, DM_REC) != 0u64
    if (rec) {
        dcPushCount(cx, s, idx, 0u64, cp)
    }
    var next = idx
    if (ch == b'C' || ch == b'R' || ch == b'N') {
        next = dcClassType(cx, mp, cp, idx)
    } else if (ch == b'F') {
        let k = dmAt(cx, s, idx + 1u64)
        if (k == b'0' || k == b'C') {
            next = dcFunctionType(cx, mp, cp, idx)
        }
    } else if (ch == b'T') {
        next = dcTupleType(cx, mp, cp, idx)
    } else if (ch == b'P') {
        // `ForwardCPointer`: the result is always past `idx`.
        next = dcType(cx, mp, cp, idx + 1u64)
    } else if (ch == b'A' || ch == b'V') {
        next = dcArrayType(cx, mp, cp, idx)
    } else if (ch == b'k') {
        dcPopIfRec(cx, cp, saved)
        return idx + 1u64
    } else if (ch == b'G') {
        let end = dcNumber(cx, s, idx + 1u64)
        next = if (end != idx + 1u64) { end } else { idx }
    } else if (ch == b'Y') {
        let changed = dcExpandAt(cx, mp, idx)
        let end = hg(cx, DM_OUTIDX)
        dcPopIfRec(cx, cp, saved)
        return if (changed == 0u64) { idx } else { end }
    } else if (dcIsPrimitiveType(ch)) {
        dcPopIfRec(cx, cp, saved)
        if (ch != b'D') {
            return idx + 1u64
        }
        return if (dmAt(cx, s, idx + 1u64) == b'h') { idx + 2u64 } else { idx }
    }
    if (rec) {
        if (next != idx) {
            dcAssign(cx, mp, dmCell(cx, s), id, cp, idx, next)
        } else {
            dcPop(cx, cp, saved)
        }
    }
    return next
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcIsCompressed(cx: UInt64, s: UInt64): Bool {
    var pos = dmFindCh(cx, s, b'Y', 0u64)
    while (pos != DM_NPOS) {
        if (dcNumber(cx, s, pos + 1u64) != pos + 1u64) {
            return true
        }
        pos = dmFindCh(cx, s, b'Y', pos + 1u64)
    }
    return false
}

// `IsVarDeclEncode`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcIsVarDecl(cx: UInt64, s: UInt64): Bool {
    hs(cx, DM_REC, 0u64)
    let ch = dmAt(cx, s, 0u64)
    var idx = 0u64
    if (ch == b'E') {
        return true
    } else if (ch == b'Y' || ch == b'K') {
        idx = dcNumber(cx, s, 1u64)
    } else if (dmIsDigit(ch)) {
        idx = dcName(cx, s, 0u64)
        if (dmAt(cx, s, idx) == b'K') {
            idx = dcNumber(cx, s, idx + 1u64)
        }
    } else {
        return false
    }
    return dmAt(cx, s, idx) == b'E'
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcSpanVar(cx: UInt64): Unit {
    let mp = cx + DM_DEC
    let start = hg(cx, DM_DCI)
    if (start >= dmLen(rawReadU64(mp))) {
        hs(cx, DM_REC, 0u64)
        return
    }
    hs(cx, DM_REC, 1u64)
    let change = dcExpandAt(cx, mp, start)
    let s = rawReadU64(mp)
    if (dmIsDigit(dmAt(cx, s, start))) {
        let idx = dcName(cx, s, start)
        if (idx != start && change == 0u64) {
            let _ = dcPush(cx, s, start, idx - start)
        }
    }
    hs(cx, DM_REC, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcSpanFunc(cx: UInt64): Unit {
    let mp = cx + DM_DEC
    let start = hg(cx, DM_DCI)
    if (start >= dmLen(rawReadU64(mp)) || dmAt(cx, rawReadU64(mp), start) == b'L') {
        return
    }
    hs(cx, DM_REC, 1u64)
    var idx = start
    var change = dcExpandAt(cx, mp, idx)
    let s = rawReadU64(mp)
    if (dmIsDigit(dmAt(cx, s, idx)) || dcIsOperator(cx, s, idx) || dcIsProp(cx, s, idx)) {
        idx = dcName(cx, s, idx)
        if (idx != start && change == 0u64) {
            let _ = dcPush(cx, s, start, dmLen(s) - start)
            let _ = dcPush(cx, s, start, idx - start)
        }
    }
    change = dcExpandAt(cx, mp, idx)
    if (dmAt(cx, rawReadU64(mp), idx) == b'K') {
        let next = dcNumber(cx, rawReadU64(mp), idx + 1u64)
        if (next != idx + 1u64 && change == 0u64) {
            let _ = dcPush(cx, rawReadU64(mp), idx, next - idx)
            idx = next
        }
    }
    if (dmAt(cx, rawReadU64(mp), idx) == b'I') {
        let next = dcTypes(cx, mp, dmCell(cx, 0u64), idx + 1u64)
        if (next != idx + 1u64) {
            idx = next
        }
    }
    if (dmAt(cx, rawReadU64(mp), idx) == b'H') {
        let _ = dcTypes(cx, mp, dmCell(cx, 0u64), idx + 1u64)
    }
    hs(cx, DM_REC, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcExtendPath(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64, entity: UInt64): UInt64 {
    let copyP = dmCell(cx, rawReadU64(mp))
    let ty = dcType(cx, mp, cp, idx + 1u64)
    var change = dcExpandAt(cx, mp, ty)
    if (dmAt(cx, rawReadU64(mp), ty) != b'U') {
        return ty
    }
    let lid = dcFileNumber(cx, rawReadU64(mp), ty + 1u64)
    if (lid != ty + 1u64 && change == 0u64) {
        dcPushCount(cx, rawReadU64(mp), ty, lid - ty, cp)
    }
    change = dcExpandAt(cx, mp, lid)
    if (dmAt(cx, rawReadU64(mp), lid) != b'K') {
        return idx
    }
    let next = dcNumber(cx, rawReadU64(mp), lid + 1u64)
    dcAssign(cx, mp, copyP, entity, cp, idx, next)
    if (next != lid + 1u64 && change == 0u64) {
        dcPushCount(cx, rawReadU64(mp), lid, next - lid, cp)
    }
    return next
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcLambdaPath(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64, entity: UInt64, change: UInt64): UInt64 {
    let s = rawReadU64(mp)
    var next = dcNumber(cx, s, idx + 1u64)
    if (next == dmLen(s) - 1u64 && dmAt(cx, s, next) == b'E') {
        return idx
    }
    if (next == idx + 1u64) {
        next = idx
    }
    if (next != idx || change > 0u64) {
        dcAssign(cx, mp, dmCell(cx, s), entity, cp, idx, next)
    }
    return next
}

// Closes a `H<params>` list started before `from`: shared tail of the generic / plain function paths.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcParamsPath(cx: UInt64, mp: UInt64, cp: UInt64, copyP: UInt64, idx: UInt64, entity: UInt64, from: UInt64): UInt64 {
    let end = dcTypes(cx, mp, cp, from)
    if (dmAt(cx, rawReadU64(mp), end) == b'E') {
        dcAssign(cx, mp, copyP, entity, cp, idx, end + 1u64)
        return end + 1u64
    }
    if (end == dmLen(rawReadU64(mp))) {
        dcAssign(cx, mp, copyP, entity, cp, idx, end)
        return end
    }
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcGenericPath(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64, entity: UInt64, from: UInt64): UInt64 {
    let copyP = dmCell(cx, rawReadU64(mp))
    let end = dcTypes(cx, mp, cp, from + 1u64)
    let ch = dmAt(cx, rawReadU64(mp), end)
    if (ch == b'E') {
        dcAssign(cx, mp, copyP, entity, cp, idx, end + 1u64)
        return end + 1u64
    }
    if (ch == b'H') {
        return dcParamsPath(cx, mp, cp, copyP, idx, entity, end + 1u64)
    }
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcNamePath(cx: UInt64, mp: UInt64, cp: UInt64, idx: UInt64, entity: UInt64, change0: UInt64): UInt64 {
    let copyP = dmCell(cx, rawReadU64(mp))
    let nameIdx = dcName(cx, rawReadU64(mp), idx)
    var next = nameIdx
    if (dmAt(cx, rawReadU64(mp), next) == b'K') {
        next = dcNumber(cx, rawReadU64(mp), next + 1u64)
    }
    if (next != idx && change0 == 0u64) {
        dcPushCount(cx, rawReadU64(mp), idx, next - idx, cp)
    }
    if (next < dmLen(rawReadU64(mp))) {
        let flag = next
        let change = dcExpandAt(cx, mp, flag)
        let ch = dmAt(cx, rawReadU64(mp), flag)
        if (ch == b'U') {
            // Differs from C++, which scans from `nameIdx + 1` even after a `K<num>_` suffix.
            // `flag + 1` is past the 'U' and is also what `dcFileNumber` returns on failure.
            next = dcFileNumber(cx, rawReadU64(mp), flag + 1u64)
            dcAssign(cx, mp, copyP, entity, cp, idx, next)
            if (next > flag + 1u64 && change == 0u64) {
                dcPushCount(cx, rawReadU64(mp), flag, next - flag, cp)
            }
            if (next <= flag + 1u64) {
                next = nameIdx
            }
        } else if (ch == b'I') {
            next = dcGenericPath(cx, mp, cp, idx, entity, flag)
        } else if (ch == b'H') {
            next = dcParamsPath(cx, mp, cp, copyP, idx, entity, nameIdx + 1u64)
        } else {
            next = nameIdx
        }
    }
    if (next == nameIdx) {
        dcSetLen(cx, entity, nameIdx - idx)
        dcPop(cx, cp, 1u64)
    }
    return next
}

// `TryParsePath`: expands the path prefix, leaves the text in `DM_DEC`, returns where the entity starts.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dcParsePath(cx: UInt64, text: UInt64): UInt64 {
    let mp = dmCell(cx, text)
    let cp = dmCell(cx, 0u64)
    hs(cx, DM_REC, 1u64)
    var idx = 0u64
    while (idx < dmLen(rawReadU64(mp)) && hg(cx, DM_OVF) == 0u64) {
        let ch = dmAt(cx, rawReadU64(mp), idx)
        let change = dcExpandAt(cx, mp, idx)
        let s = rawReadU64(mp)
        let copyP = dmCell(cx, s)
        rawWriteU64(cp, dcPush(cx, s, idx, 0u64))
        let entity = hg(cx, DM_TN) - 1u64
        var next = idx
        if (ch == b'0') {
            next = dcNumber(cx, s, idx + 1u64)
            if (next != idx + 1u64) {
                dcAssign(cx, mp, copyP, entity, cp, idx, next)
            }
            if (next == idx + 1u64 || change > 0u64) {
                next = idx
            }
        } else if (dmIsDigit(ch) || dcIsOperator(cx, s, idx) || dcIsProp(cx, s, idx)) {
            next = dcNamePath(cx, mp, cp, idx, entity, change)
        } else if (ch == b'X') {
            next = dcExtendPath(cx, mp, cp, idx, entity)
        } else if (ch == b'L') {
            next = dcLambdaPath(cx, mp, cp, idx, entity, change)
        } else if (dmLen(dmStdPkg(cx, s, idx)) != 0u64) {
            next = dcPackage(cx, mp, cp, idx)
            if (next != idx || change == 0u64) {
                dcAssign(cx, mp, copyP, entity, cp, idx, next)
            }
        }
        if (next == idx) {
            dcPop(cx, cp, 0u64)
            break
        }
        idx = next
    }
    hs(cx, DM_DEC, rawReadU64(mp))
    hs(cx, DM_REC, 0u64)
    return idx
}

// `CJMangledDeCompression`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmDecompress(cx: UInt64, name: UInt64): UInt64 {
    if (!dcIsCompressed(cx, name) || dmAt(cx, name, 0u64) != b'_' || dmAt(cx, name, 1u64) != b'C') {
        return name
    }
    var pid = if (dmAt(cx, name, 2u64) == b'V') { 3u64 } else { 2u64 }
    let a = dmAt(cx, name, pid)
    let b = dmAt(cx, name, pid + 1u64)
    if (a == b'G' && (b == b'V' || b == b'P' || b == b'F')) {
        return name
    }
    if (a == b'P' && b == b'I') {
        pid = pid + 2u64
        hs(cx, DM_DCI, dcParsePath(cx, dmFrom(name, pid)))
        if (dcIsCompressed(cx, hg(cx, DM_DEC))) {
            dcSpanFunc(cx)
        }
        return dmCat(cx, dmSub(name, 0u64, pid), hg(cx, DM_DEC))
    }
    if (a != b'N') {
        return dmFrom(name, pid)
    }
    pid = pid + 1u64
    hs(cx, DM_DCI, dcParsePath(cx, dmFrom(name, pid)))
    let rest = dmFrom(hg(cx, DM_DEC), hg(cx, DM_DCI))
    if (dcIsCompressed(cx, rest)) {
        if (dcIsVarDecl(cx, rest)) {
            dcSpanVar(cx)
        } else {
            dcSpanFunc(cx)
        }
    }
    return dmCat(cx, dmSub(name, 0u64, pid), hg(cx, DM_DEC))
}
