// Layer 3c (`rt_eh`) — Cangjie symbol demangler behind managed stack traces.
//
// C++ anchor: `Demangler/Demangler.cpp` (`Demangler<T>`, `DemangleInfo<T>`). `ehDemangle` replaces
// `Demangler::Demangle` / `Demangler::DemangleClassType` for `UnwindStack/MangleNameHelper.cpp`.
//
// A `DemangleInfo` is a record of seven `UInt64` slots in the scratch buffer (`DI_*`); functions pass
// its absolute address. `DM_CI` / `DM_VALID` / `DM_MN` are the `currentIndex` / `isValid` /
// `mangledName` members. Error texts of `Reject` are debug-only in C++ and are not carried over.

package rt_eh

import rt_mem.{rawWriteU8, rawReadU64, rawWriteU64, rawMemCopy, rawMemZero}

const DI_TYPE: UInt64 = 0u64
const DI_PKG: UInt64 = 8u64
const DI_ARGS: UInt64 = 16u64
const DI_CONSTRAINTS: UInt64 = 24u64
const DI_GENERICS: UInt64 = 32u64
const DI_PARAMS: UInt64 = 40u64
const DI_NAME: UInt64 = 48u64
const DI_BYTES: UInt64 = 56u64

// `TypeKind`, reduced to the distinctions `GetFullName` makes. 2..5 are the function-like kinds.
const TK_NAME: UInt64 = 0u64
const TK_COMMON_DECL: UInt64 = 1u64
const TK_FUNCTION_DECL: UInt64 = 2u64
const TK_LAMBDA: UInt64 = 3u64
const TK_FUNCTION: UInt64 = 4u64
const TK_WRAPPED: UInt64 = 5u64

const DM_MAX_ARGS: UInt64 = 16u64
const DM_FILE_HASH_LEN: UInt64 = 13u64

const EH_DEMANGLE_SIMPLIFY_GENERICS: UInt64 = 1u64
const EH_DEMANGLE_CLASS_TYPE: UInt64 = 2u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diNew(cx: UInt64, name: UInt64, kind: UInt64): UInt64 {
    let off = dmAlloc(cx, DI_BYTES)
    let di = if (off == 0u64) { cx + DM_SPARE_DI } else { cx + off }
    rawMemZero(di, DI_BYTES)
    rawWriteU64(di + DI_TYPE, kind)
    rawWriteU64(di + DI_NAME, name)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dg(di: UInt64, field: UInt64): UInt64 {
    return rawReadU64(di + field)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ds(di: UInt64, field: UInt64, v: UInt64): Unit {
    rawWriteU64(di + field, v)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diAppend(cx: UInt64, di: UInt64, field: UInt64, s: UInt64): Unit {
    ds(di, field, dmCat(cx, dg(di, field), s))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func diFunctionLike(di: UInt64): Bool {
    let kind = dg(di, DI_TYPE)
    return kind >= TK_FUNCTION_DECL && kind <= TK_WRAPPED
}

// `GetIdentifier`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diIdentifier(cx: UInt64, di: UInt64): UInt64 {
    let name = dg(di, DI_NAME)
    let n = dmLen(name)
    if (n >= 2u64 && dmAt(cx, name, 0u64) == b'<' && dmAt(cx, name, n - 1u64) == b'>') {
        return dmSub(name, 1u64, n - 2u64)
    }
    return name
}

// `GetArgTypesName`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diArgs(cx: UInt64, di: UInt64, argsNum: UInt64): UInt64 {
    let args = dg(di, DI_ARGS)
    if (dmLen(args) == 0u64) {
        return if (diFunctionLike(di)) { dmLit8(cx, 0x2928u64, 2u64) /* "()" */ } else { 0u64 }
    }
    if (diFunctionLike(di)) {
        return dmCat3(cx, dmLit8(cx, 0x28u64, 1u64) /* "(" */, args, dmLit8(cx, 0x29u64, 1u64) /* ")" */)
    }
    let open = dmCat(cx, dmLit8(cx, 0x3cu64, 1u64) /* "<" */, args)
    if (argsNum != 0u64) {
        return dmCat(cx, dmCat3(cx, open, dmLit8(cx, 0x242cu64, 2u64) /* ",$" */, dmUIntToStr(cx, argsNum)), dmLit8(cx, 0x3eu64, 1u64) /* ">" */)
    }
    return dmCat(cx, open, dmLit8(cx, 0x3eu64, 1u64) /* ">" */)
}

// `GetFullName`. `GENERIC_CONSTRAINTS` records are never built by the demangler, so that arm is absent.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diFullName(cx: UInt64, di: UInt64, argsNum: UInt64): UInt64 {
    let kind = dg(di, DI_TYPE)
    let constraints = dg(di, DI_CONSTRAINTS)
    if (kind == TK_FUNCTION) {
        let name = dmCat3(cx, diArgs(cx, di, 0u64), dmLit8(cx, 0x203e2d20u64, 4u64) /* " -> " */, dg(di, DI_NAME))
        if (dmLen(constraints) == 0u64) {
            return name
        }
        return dmCat(cx, dmCat3(cx, dmLit8(cx, 0x28u64, 1u64) /* "(" */, name, dmLit8(cx, 0x29u64, 1u64) /* ")" */), constraints)
    }
    let ident = diIdentifier(cx, di)
    var full = ident
    if (!diFunctionLike(di) && kind != TK_COMMON_DECL) {
        let pkg = dg(di, DI_PKG)
        full = if (dmLen(pkg) != 0u64 && dmLen(ident) != 0u64) {
            dmCat3(cx, pkg, dmLit8(cx, 0x3a3au64, 2u64) /* "::" */, ident)
        } else {
            dmCat(cx, pkg, ident)
        }
    }
    return dmCat(cx, dmCat3(cx, full, dg(di, DI_GENERICS), diArgs(cx, di, argsNum)), constraints)
}

// `Reject`: consumes the rest of the input and yields a copy of `dumpDi`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmReject(cx: UInt64): UInt64 {
    hs(cx, DM_VALID, 0u64)
    hs(cx, DM_CI, dmLen(hg(cx, DM_MN)))
    return diNew(cx, hg(cx, DM_DUMP), TK_NAME)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmOk(cx: UInt64): Bool {
    return hg(cx, DM_VALID) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmMore(cx: UInt64): Bool {
    return hg(cx, DM_CI) < dmLen(hg(cx, DM_MN))
}

// Character at `currentIndex + ahead`, 0 past the end.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmPeek(cx: UInt64, ahead: UInt64): UInt8 {
    return dmAt(cx, hg(cx, DM_MN), hg(cx, DM_CI) + ahead)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmStep(cx: UInt64, n: UInt64): Unit {
    hs(cx, DM_CI, hg(cx, DM_CI) + n)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmNotEnd(cx: UInt64): Bool {
    return dmMore(cx) && dmPeek(cx, 0u64) != b'E'
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmSkip(cx: UInt64, ch: UInt8): Unit {
    if (dmMore(cx) && dmPeek(cx, 0u64) == ch) {
        dmStep(cx, 1u64)
    } else {
        let _ = dmReject(cx)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmSkipOptional(cx: UInt64, ch: UInt8): Unit {
    if (dmMore(cx) && dmPeek(cx, 0u64) == ch) {
        dmStep(cx, 1u64)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmIsOperatorName(cx: UInt64): Bool {
    let id = hg(cx, DM_CI) + 2u64
    let mn = hg(cx, DM_MN)
    if (id >= dmLen(mn)) {
        return false
    }
    let next = dmAt(cx, mn, id)
    return (next == b'I' || next == b'H' || next == b'K') && dmLen(dmOperator(cx, mn, id - 2u64)) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dmIsPrimitive(ch: UInt8): Bool {
    return ch != b'v' && dcIsPrimitiveType(ch)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmIsQualified(cx: UInt64): Bool {
    if (!dmMore(cx)) {
        return false
    }
    let ch = dmPeek(cx, 0u64)
    return dmIsPrimitive(ch) || ch == b'C' || ch == b'R' || ch == b'F' || ch == b'N' || ch == b'T' ||
        ch == b'P' || ch == b'A' || ch == b'k' || ch == b'V' || ch == b'G'
}

// `DemangleLength`, including `atoi`'s saturation and truncation to 32 bits.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmLength(cx: UInt64): UInt64 {
    if (!dmMore(cx)) {
        let _ = dmReject(cx)
        return 0u64
    }
    if (dmPeek(cx, 0u64) == b'0') {
        dmStep(cx, 1u64)
        return 0u64
    }
    let limit = 0x7FFFFFFFFFFFFFFFu64
    var v = 0u64
    hs(cx, DM_VALID, 0u64)
    while (dmMore(cx) && dmIsDigit(dmPeek(cx, 0u64))) {
        if (v > limit / 10u64) {
            v = limit
        } else {
            v = v * 10u64 + UInt64(dmPeek(cx, 0u64)) - 48u64
            if (v > limit) {
                v = limit
            }
        }
        dmStep(cx, 1u64)
        hs(cx, DM_VALID, 1u64)
    }
    return v & 0xFFFFFFFFu64
}

// `DemangleStringName`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmStringName(cx: UInt64): UInt64 {
    let n = dmLength(cx)
    let mn = hg(cx, DM_MN)
    let ci = hg(cx, DM_CI)
    if (n == 0u64 || n > dmLen(mn) - ci) {
        let _ = dmReject(cx)
        return 0u64
    }
    dmStep(cx, n)
    return dmSub(mn, ci, n)
}

// `DemangleManglingNumber`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmNumber(cx: UInt64): UInt64 {
    var v = 0u64
    var digits = 0u64
    var bad = false
    while (true) {
        if (!dmMore(cx)) {
            let _ = dmReject(cx)
            return 0u64
        }
        let ch = dmPeek(cx, 0u64)
        dmStep(cx, 1u64)
        if (ch == b'_') {
            break
        }
        let d = dmBase62(ch)
        bad = bad || d == 62u64
        v = v * 62u64 + d
        digits = digits + 1u64
    }
    if (digits == 0u64) {
        return 0u64
    }
    if (bad) {
        let _ = dmReject(cx)
        return 0u64
    }
    return v + 1u64
}

// `DemangleFileName`: `U<file>$` or `U` followed by a 13 character hash.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmFileName(cx: UInt64): Unit {
    dmSkip(cx, b'U')
    var n = 0u64
    var bad = false
    while (n < DM_FILE_HASH_LEN) {
        if (!dmMore(cx)) {
            let _ = dmReject(cx)
            return
        }
        let ch = dmPeek(cx, 0u64)
        dmStep(cx, 1u64)
        if (ch == b'$') {
            return
        }
        bad = bad || dmBase62(ch) == 62u64
        n = n + 1u64
    }
    if (bad) {
        let _ = dmReject(cx)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmSkipLocalCounter(cx: UInt64): Unit {
    if (dmMore(cx) && dmPeek(cx, 0u64) == b'K') {
        dmStep(cx, 1u64)
        let _ = dmNumber(cx)
    }
}

// `ReplaceString(pkg, "$", "/")`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmModuleSplit(cx: UInt64, s: UInt64): UInt64 {
    if (dmFindCh(cx, s, b'$', 0u64) == DM_NPOS) {
        return s
    }
    let n = dmLen(s)
    let off = dmAlloc(cx, n)
    if (off == 0u64) {
        return 0u64
    }
    var i = 0u64
    while (i < n) {
        let ch = dmAt(cx, s, i)
        rawWriteU8(cx + off + i, if (ch == b'$') { b'/' } else { ch })
        i = i + 1u64
    }
    return dmStr(off, n)
}

// `DemanglePackageName`, reduced to the package text.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmPackageName(cx: UInt64): UInt64 {
    if (!dmMore(cx)) {
        let _ = dmReject(cx)
        return 0u64
    }
    var pkg = dmStdPkg(cx, hg(cx, DM_MN), hg(cx, DM_CI))
    if (dmLen(pkg) != 0u64) {
        dmStep(cx, 2u64)
    } else if (!dmIsDigit(dmPeek(cx, 0u64))) {
        let _ = dmReject(cx)
        return 0u64
    }
    if (!dmMore(cx)) {
        let _ = dmReject(cx)
        return 0u64
    }
    if (dmPeek(cx, 0u64) == b'0') {
        dmStep(cx, 1u64)
        return 0u64
    }
    if (dmLen(pkg) == 0u64) {
        pkg = dmStringName(cx)
        let pos = dmFindCh(cx, pkg, b':', 0u64)
        if (pos != DM_NPOS && dmLen(pkg) - pos > 1u64) {
            pkg = dmCat3(cx, dmSub(pkg, 0u64, pos), dmLit8(cx, 0x3au64, 1u64) /* ":" */, dmFrom(pkg, pos))
        }
    }
    if (dmMore(cx) && dmPeek(cx, 0u64) == b'U') {
        dmFileName(cx)
    }
    return dmModuleSplit(cx, pkg)
}

// `DemangleModeSet`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmModeSet(cx: UInt64): UInt64 {
    let lead = dmPeek(cx, 0u64)
    if (lead != b'Q' && lead != b'W') {
        return 0u64
    }
    var result = dmLit8(cx, 0x4020u64, 2u64) /* " @" */
    dmStep(cx, 1u64)
    while (dmMore(cx)) {
        let ch = dmPeek(cx, 0u64)
        if (ch == b'E') {
            dmStep(cx, 1u64)
            return result
        }
        if (ch == b'L') {
            result = dmCat(cx, result, dmLit8(cx, 0x216c61636f6c20u64, 7u64) /* " local!" */)
        } else if (ch == b'l') {
            result = dmCat(cx, result, dmLit8(cx, 0x3f6c61636f6c20u64, 7u64) /* " local?" */)
        } else {
            break
        }
        dmStep(cx, 1u64)
    }
    let _ = dmReject(cx)
    return 0u64
}

// `AppendModeTypeIfExists`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmMode(cx: UInt64, di: UInt64): Unit {
    diAppend(cx, di, DI_CONSTRAINTS, dmModeSet(cx))
}

// `TakeTrailingModeSet(di.genericConstraints)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmTakeMode(cx: UInt64, di: UInt64): UInt64 {
    let text = dg(di, DI_CONSTRAINTS)
    var rest = text
    while (dmEnds(cx, rest, dmLit8(cx, 0x216c61636f6c20u64, 7u64) /* " local!" */) || dmEnds(cx, rest, dmLit8(cx, 0x3f6c61636f6c20u64, 7u64) /* " local?" */)) {
        rest = dmSub(rest, 0u64, dmLen(rest) - 7u64)
    }
    if (!dmEnds(cx, rest, dmLit8(cx, 0x4020u64, 2u64) /* " @" */)) {
        return 0u64
    }
    let keep = dmLen(rest) - 2u64
    ds(di, DI_CONSTRAINTS, dmSub(text, 0u64, keep))
    return dmFrom(text, keep)
}

// `genericTypefilter`: identity, or `MangleNameHelper::RemoveGenericTypeName`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmFilter(cx: UInt64, s: UInt64): UInt64 {
    if (hg(cx, DM_SIMPLIFY) == 0u64) {
        return s
    }
    var out = 0u64
    var depth = 0u64
    var from = 0u64
    var i = 0u64
    while (i < dmLen(s)) {
        let ch = dmAt(cx, s, i)
        if (ch == b'<') {
            if (depth == 0u64) {
                out = dmCat(cx, out, dmSub(s, from, i + 1u64 - from))
            }
            depth = depth + 1u64
        } else if (ch == b'>' && depth != 0u64) {
            depth = depth - 1u64
            if (depth == 0u64) {
                out = dmCat(cx, out, dmLit8(cx, 0x3e2e2e2eu64, 4u64) /* "...>" */)
                from = i + 1u64
            }
        }
        i = i + 1u64
    }
    return if (depth == 0u64) { dmCat(cx, out, dmFrom(s, from)) } else { out }
}

// `DemangleArgTypes(", ")`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmArgTypes(cx: UInt64): UInt64 {
    let mn = hg(cx, DM_MN)
    if (hg(cx, DM_CI) + 1u64 == dmLen(mn) && dmPeek(cx, 0u64) == b'v') {
        dmStep(cx, 1u64)
        return 0u64
    }
    var result = 0u64
    var first = true
    while (dmNotEnd(cx)) {
        dmSkipOptional(cx, b'_')
        if (dmMore(cx) && dmPeek(cx, 0u64) == b'$') {
            break
        }
        let cur = dmNextUnit(cx)
        if (!dmOk(cx)) {
            return 0u64
        }
        dmMode(cx, cur)
        if (!first) {
            result = dmCat(cx, result, dmLit8(cx, 0x202cu64, 2u64) /* ", " */)
        }
        result = dmCat(cx, result, diFullName(cx, cur, 0u64))
        first = false
    }
    return result
}

// `DemangleType`: one mandatory type argument.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmType(cx: UInt64): UInt64 {
    let di = diNew(cx, 0u64, TK_NAME)
    if (dmIsQualified(cx)) {
        let cur = dmNextUnit(cx)
        if (dmOk(cx)) {
            dmMode(cx, cur)
            ds(di, DI_CONSTRAINTS, dmTakeMode(cx, cur))
            ds(di, DI_ARGS, diFullName(cx, cur, 0u64))
            return di
        }
    }
    hs(cx, DM_VALID, 0u64)
    return di
}

// `DemangleGenericTypes`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmGenericTypes(cx: UInt64, relocateMode: Bool): UInt64 {
    let di = diNew(cx, 0u64, TK_NAME)
    var args = 0u64
    var first = true
    while (dmNotEnd(cx) && !dmIsDigit(dmPeek(cx, 0u64)) && dmPeek(cx, 0u64) != b'H' && !dmIsOperatorName(cx)) {
        let cur = dmNextUnit(cx)
        if (!dmOk(cx)) {
            break
        }
        dmMode(cx, cur)
        if (relocateMode) {
            diAppend(cx, di, DI_CONSTRAINTS, dmTakeMode(cx, cur))
        }
        if (!first) {
            args = dmCat(cx, args, dmLit8(cx, 0x2cu64, 1u64) /* "," */)
        }
        args = dmCat(cx, args, diFullName(cx, cur, 0u64))
        first = false
    }
    ds(di, DI_ARGS, args)
    return di
}

// `DemangleFunctionParameterTypes`, reduced to its `args`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmParamTypes(cx: UInt64): UInt64 {
    var prefix = 0u64
    if (dmPeek(cx, 0u64) == b'W') {
        prefix = dmCat(cx, dmLit8(cx, 0x73696874u64, 4u64) /* "this" */, dmModeSet(cx))
    }
    var args = 0u64
    if (dmPeek(cx, 0u64) == b'v') {
        dmStep(cx, 1u64)
    } else {
        var first = true
        while (dmNotEnd(cx) && !dmIsDigit(dmPeek(cx, 0u64)) && dmPeek(cx, 0u64) != b'Q' &&
            dmPeek(cx, 0u64) != b'W') {
            let cur = dmNextUnit(cx)
            if (!dmOk(cx)) {
                break
            }
            dmMode(cx, cur)
            if (!first) {
                args = dmCat(cx, args, dmLit8(cx, 0x202cu64, 2u64) /* ", " */)
            }
            args = dmCat(cx, args, diFullName(cx, cur, 0u64))
            first = false
        }
    }
    if (dmLen(prefix) == 0u64) {
        return args
    }
    return if (dmLen(args) == 0u64) { prefix } else { dmCat3(cx, prefix, dmLit8(cx, 0x202cu64, 2u64) /* ", " */, args) }
}

// Joins the first `n` slots of the pending-component array with `::`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmJoin(cx: UInt64, slots: UInt64, n: UInt64): UInt64 {
    var out = if (n == 0u64) { 0u64 } else { rawReadU64(slots) }
    var i = 1u64
    while (i < n) {
        out = dmCat3(cx, out, dmLit8(cx, 0x3a3au64, 2u64) /* "::" */, rawReadU64(slots + i * 8u64))
        i = i + 1u64
    }
    return out
}

// `DemangleNestedDecls`. As in C++, components are flushed in groups of 16 and no `::` is written
// between two groups; a lambda or extend component never triggers the flush.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmNested(cx: UInt64, isClass: Bool, isParamInit: Bool): UInt64 {
    let slotsOff = dmAlloc(cx, DM_MAX_ARGS * 8u64)
    if (slotsOff == 0u64) {
        return dmReject(cx)
    }
    let slots = cx + slotsOff
    rawMemZero(slots, DM_MAX_ARGS * 8u64)
    var i = 0u64
    var result = 0u64
    var kind = TK_COMMON_DECL
    var lastParams = 0u64
    while (dmNotEnd(cx)) {
        kind = TK_COMMON_DECL
        let slot = slots + (i % DM_MAX_ARGS) * 8u64
        let ch = dmPeek(cx, 0u64)
        if (ch == b'L') {
            dmStep(cx, 1u64)
            rawWriteU64(slot, dmCat(cx, dmLit8(cx, 0x2e6164626d616cu64, 7u64) /* "lambda." */, dmUIntToStr(cx, dmNumber(cx))))
            i = i + 1u64
            kind = TK_LAMBDA
            continue
        }
        if (ch == b'X') {
            dmStep(cx, 1u64)
            if (!dmIsQualified(cx)) {
                return dmReject(cx)
            }
            rawWriteU64(slot, diIdentifier(cx, dmNextUnit(cx)))
            i = i + 1u64
            if (dmMore(cx) && dmPeek(cx, 0u64) == b'U') {
                dmFileName(cx)
            }
            dmSkipLocalCounter(cx)
            continue
        }
        let cur = diNew(cx, 0u64, TK_NAME)
        if (dmIsOperatorName(cx)) {
            ds(cur, DI_NAME, dmOperator(cx, hg(cx, DM_MN), hg(cx, DM_CI)))
            dmStep(cx, 2u64)
        } else {
            ds(cur, DI_NAME, dmStringName(cx))
            let kindCh = dmPeek(cx, 1u64)
            if (dmPeek(cx, 0u64) == b'p' && (kindCh == b's' || kindCh == b'g')) {
                diAppend(cx, cur, DI_NAME, if (kindCh == b's') { dmLit8(cx, 0x7465733a3au64, 5u64) /* "::set" */ } else { dmLit8(cx, 0x7465673a3au64, 5u64) /* "::get" */ })
                dmStep(cx, 2u64)
            }
        }
        if (!dmMore(cx)) {
            rawWriteU64(slot, diFullName(cx, cur, 0u64))
            i = i + 1u64
            break
        }
        dmSkipLocalCounter(cx)
        if (!dmOk(cx)) {
            return dmReject(cx)
        }
        if (dmPeek(cx, 0u64) == b'I') {
            dmStep(cx, 1u64)
            ds(cur, DI_GENERICS, dmFilter(cx, diFullName(cx, dmGenericTypes(cx, false), 0u64)))
            if (!isClass) {
                dmSkipOptional(cx, b'E')
            }
        }
        if (dmPeek(cx, 0u64) == b'H') {
            dmStep(cx, 1u64)
            kind = TK_FUNCTION_DECL
            ds(cur, DI_PARAMS, dmParamTypes(cx))
            dmSkipOptional(cx, b'E')
            dmMode(cx, cur)
        }
        if (i != 0u64 && i % DM_MAX_ARGS == 0u64) {
            result = dmCat(cx, result, dmJoin(cx, slots, DM_MAX_ARGS))
            rawMemZero(slots, DM_MAX_ARGS * 8u64)
        }
        i = i + 1u64
        var text = diFullName(cx, cur, 0u64)
        lastParams = dg(cur, DI_PARAMS)
        if (isParamInit && dmNotEnd(cx) && dmLen(lastParams) != 0u64) {
            text = dmCat(cx, dmCat3(cx, text, dmLit8(cx, 0x28u64, 1u64) /* "(" */, lastParams), dmLit8(cx, 0x29u64, 1u64) /* ")" */)
        }
        rawWriteU64(slot, text)
    }
    let remaining = if (i == 0u64) { 0u64 } else { (i - 1u64) % DM_MAX_ARGS + 1u64 }
    let res = diNew(cx, dmCat(cx, result, dmJoin(cx, slots, remaining)), kind)
    ds(res, DI_PARAMS, lastParams)
    return res
}

// Shared body of `DemangleCommonDecl` and `DemangleParamInit`: package, then nested components.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmPkgAndNested(cx: UInt64, isClass: Bool, isParamInit: Bool): UInt64 {
    let pkg = dmPackageName(cx)
    let di = dmNested(cx, isClass, isParamInit)
    if (!dmOk(cx) || dmLen(dg(di, DI_NAME)) == 0u64) {
        return dmReject(cx)
    }
    ds(di, DI_PKG, pkg)
    if (dg(di, DI_TYPE) == TK_FUNCTION_DECL) {
        ds(di, DI_ARGS, dg(di, DI_PARAMS))
    }
    return di
}

// `DemangleCommonDecl`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmCommonDecl(cx: UInt64, isClass: Bool): UInt64 {
    if (!dmMore(cx)) {
        return dmReject(cx)
    }
    let isGlobalVar = dmPeek(cx, 0u64) != b'N'
    if (isGlobalVar) {
        if (dmPeek(cx, 0u64) != b'G' || dmPeek(cx, 1u64) != b'V') {
            return dmReject(cx)
        }
        dmStep(cx, 2u64)
    } else {
        dmStep(cx, 1u64)
    }
    let di = dmPkgAndNested(cx, isClass, false)
    if (isGlobalVar && dmOk(cx)) {
        ds(di, DI_TYPE, TK_COMMON_DECL)
    }
    return di
}

// `DemangleClass` for class / struct / enum.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmClass(cx: UInt64): UInt64 {
    dmStep(cx, 1u64)
    let di = dmCommonDecl(cx, true)
    ds(di, DI_TYPE, TK_NAME)
    dmSkipOptional(cx, b'E')
    dmMode(cx, di)
    return di
}

// `DemangleFunction` / `DemangleCFuncType`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmFunctionType(cx: UInt64): UInt64 {
    dmStep(cx, 2u64)
    let ret = dmNextUnit(cx)
    dmMode(cx, ret)
    let di = diNew(cx, diFullName(cx, ret, 0u64), TK_FUNCTION)
    ds(di, DI_ARGS, dmArgTypes(cx))
    dmSkip(cx, b'E')
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmTuple(cx: UInt64): UInt64 {
    let di = diNew(cx, dmLit8(cx, 0x656c707554u64, 5u64) /* "Tuple" */, TK_NAME)
    dmStep(cx, 1u64)
    let _ = dmNumber(cx)
    ds(di, DI_GENERICS, dmFilter(cx, diFullName(cx, dmGenericTypes(cx, false), 0u64)))
    dmSkip(cx, b'E')
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmRawArray(cx: UInt64): UInt64 {
    let di = diNew(cx, dmLit8(cx, 0x7961727241776152u64, 8u64) /* "RawArray" */, TK_NAME)
    dmStep(cx, 1u64)
    var dim = dmNumber(cx)
    while (dim != 0u64 && hg(cx, DM_OVF) == 0u64) {
        diAppend(cx, di, DI_CONSTRAINTS, dmLit8(cx, 0x5d5bu64, 2u64) /* "[]" */)
        dim = dim - 1u64
    }
    let elem = dmNextUnit(cx)
    diAppend(cx, di, DI_CONSTRAINTS, dmTakeMode(cx, elem))
    ds(di, DI_ARGS, diFullName(cx, elem, 0u64))
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmVArray(cx: UInt64): UInt64 {
    let di = diNew(cx, dmLit8(cx, 0x796172724156u64, 6u64) /* "VArray" */, TK_NAME)
    dmStep(cx, 1u64)
    let num = dmNumber(cx) & 0xFFFFFFFFu64
    let generic = dmGenericTypes(cx, true)
    ds(di, DI_CONSTRAINTS, dg(generic, DI_CONSTRAINTS))
    ds(generic, DI_CONSTRAINTS, 0u64)
    ds(di, DI_GENERICS, diFullName(cx, generic, num))
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmCPointer(cx: UInt64): UInt64 {
    let di = diNew(cx, dmLit8(cx, 0x7265746e696f5043u64, 8u64) /* "CPointer" */, TK_NAME)
    dmStep(cx, 1u64)
    let elem = dmType(cx)
    ds(di, DI_CONSTRAINTS, dg(elem, DI_CONSTRAINTS))
    ds(elem, DI_CONSTRAINTS, 0u64)
    ds(di, DI_GENERICS, dmFilter(cx, diFullName(cx, elem, 0u64)))
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmGenericParam(cx: UInt64): UInt64 {
    dmStep(cx, 1u64)
    let di = diNew(cx, dmCat(cx, dmLit8(cx, 0x54u64, 1u64) /* "T" */, dmUIntToStr(cx, dmNumber(cx))), TK_NAME)
    dmMode(cx, di)
    return di
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmPrimitiveType(cx: UInt64, ch: UInt8): UInt64 {
    if (ch == b'D') {
        if (dmPeek(cx, 1u64) != b'h') {
            return dmReject(cx)
        }
        dmStep(cx, 1u64)
    }
    dmStep(cx, 1u64)
    let di = diNew(cx, dmPrimitive(cx, ch), TK_NAME)
    dmMode(cx, di)
    return di
}

// `DemangleByPrefix`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmByPrefix(cx: UInt64): UInt64 {
    if (!dmMore(cx) || hg(cx, DM_OVF) != 0u64) {
        return dmReject(cx)
    }
    let ch = dmPeek(cx, 0u64)
    if (ch == b'C' || ch == b'R' || ch == b'N') {
        return dmClass(cx)
    }
    if (ch == b'F') {
        let k = dmPeek(cx, 1u64)
        return if (k == b'0' || k == b'C') { dmFunctionType(cx) } else { dmReject(cx) }
    }
    if (ch == b'T') {
        return dmTuple(cx)
    }
    if (ch == b'P') {
        return dmCPointer(cx)
    }
    if (ch == b'A') {
        return dmRawArray(cx)
    }
    if (ch == b'V') {
        return dmVArray(cx)
    }
    if (ch == b'k') {
        dmStep(cx, 1u64)
        let di = diNew(cx, dmLit8(cx, 0x676e6972745343u64, 7u64) /* "CString" */, TK_NAME)
        dmMode(cx, di)
        return di
    }
    if (ch == b'G') {
        return dmGenericParam(cx)
    }
    if (dmIsDigit(ch)) {
        return diNew(cx, dmStringName(cx), TK_NAME)
    }
    if (dmIsPrimitive(ch)) {
        return dmPrimitiveType(cx, ch)
    }
    if (dmIsOperatorName(cx)) {
        let di = diNew(cx, dmOperator(cx, hg(cx, DM_MN), hg(cx, DM_CI)), TK_NAME)
        dmStep(cx, 2u64)
        return di
    }
    return dmReject(cx)
}

// `DemangleNextUnit`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmNextUnit(cx: UInt64): UInt64 {
    let di = dmByPrefix(cx)
    return if (dmOk(cx)) { di } else { dmReject(cx) }
}

// `DemangleDefaultParamFunction`: `$<name>_<index><types>`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmDefaultParam(cx: UInt64): UInt64 {
    let mn = hg(cx, DM_MN)
    let pos = dmFindCh(cx, mn, b'_', hg(cx, DM_CI))
    if (pos == DM_NPOS || !dmIsDigit(dmAt(cx, mn, pos + 1u64))) {
        return dmReject(cx)
    }
    dmStep(cx, 1u64)
    let ci = hg(cx, DM_CI)
    let di = diNew(cx, dmSub(mn, ci, pos - ci), TK_FUNCTION_DECL)
    hs(cx, DM_CI, pos + 1u64)
    let _ = dmLength(cx)
    if (!dmNotEnd(cx)) {
        return dmReject(cx)
    }
    ds(di, DI_ARGS, dmArgTypes(cx))
    return di
}

// `DemangleDecl`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmDecl(cx: UInt64): UInt64 {
    if (dmPeek(cx, 0u64) != b'_' || dmPeek(cx, 1u64) != b'C') {
        return dmReject(cx)
    }
    dmStep(cx, 2u64)
    let di = dmCommonDecl(cx, false)
    if (dg(di, DI_TYPE) == TK_LAMBDA || !dmOk(cx) || !dmNotEnd(cx)) {
        return di
    }
    ds(di, DI_TYPE, TK_FUNCTION_DECL)
    ds(di, DI_ARGS, dmArgTypes(cx))
    if (!dmOk(cx)) {
        return dmReject(cx)
    }
    if (dmPeek(cx, 0u64) == b'$') {
        let dpf = dmDefaultParam(cx)
        if (!dmOk(cx)) {
            return dmReject(cx)
        }
        ds(di, DI_NAME, dmCat3(cx, diFullName(cx, di, 0u64), dmLit8(cx, 0x3a3au64, 2u64) /* "::" */, dg(dpf, DI_NAME)))
        ds(di, DI_ARGS, dg(dpf, DI_ARGS))
    }
    return di
}

// `DemangleGlobalInit`: `_CGP` / `_CGF`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmGlobalInit(cx: UInt64): UInt64 {
    let isPackage = dmPeek(cx, 3u64) == b'P'
    dmStep(cx, 4u64)
    let pkg = dmPackageName(cx)
    let prefix = dmCat(cx, pkg, if (isPackage) { dmLit16(cx, 0x67616b6361703a3au64, 0x65u64, 9u64) /* "::package" */ } else { dmLit8(cx, 0x656c69663a3au64, 6u64) /* "::file" */ })
    let mn = hg(cx, DM_MN)
    let suffix = if (dmEnds(cx, mn, dmLit8(cx, 0x76487269u64, 4u64) /* "irHv" */)) {
        dmLit16(cx, 0x5f6c61626f6c675fu64, 0x7465736572u64, 13u64) /* "_global_reset" */
    } else if (dmEnds(cx, mn, dmLit8(cx, 0x76486669u64, 4u64) /* "ifHv" */)) {
        dmLit32(cx, 0x5f6c61626f6c675fu64, 0x7365725f67616c66u64, 0x7465u64, 0x0u64, 18u64) /* "_global_flag_reset" */
    } else if (dmEnds(cx, mn, dmLit8(cx, 0x76486c69u64, 4u64) /* "ilHv" */)) {
        dmLit32(cx, 0x5f6c61626f6c675fu64, 0x74696c5f74696e69u64, 0x6c617265u64, 0x0u64, 20u64) /* "_global_init_literal" */
    } else if (dmEnds(cx, mn, dmLit8(cx, 0x76486966u64, 4u64) /* "fiHv" */)) {
        dmLit32(cx, 0x5f6c61626f6c675fu64, 0x706d695f74696e69u64, 0x7374726fu64, 0x0u64, 20u64) /* "_global_init_imports" */
    } else if (dmEnds(cx, mn, dmLit8(cx, 0x76486c66u64, 4u64) /* "flHv" */)) {
        dmLit32(cx, 0x5f6c61626f6c675fu64, 0x706d695f74696e69u64, 0x6574696c5f74726fu64, 0x6c6172u64, 27u64) /* "_global_init_import_literal" */
    } else if (dmEnds(cx, mn, dmLit8(cx, 0x76486969u64, 4u64) /* "iiHv" */)) {
        dmLit16(cx, 0x5f6c61626f6c675fu64, 0x74696e69u64, 12u64) /* "_global_init" */
    } else {
        return dmReject(cx)
    }
    return diNew(cx, dmCat(cx, prefix, suffix), TK_NAME)
}

// `Demangle(false)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dmDemangle(cx: UInt64): UInt64 {
    if (!dmMore(cx)) {
        return dmReject(cx)
    }
    let mn = dmDecompress(cx, hg(cx, DM_MN))
    hs(cx, DM_MN, mn)
    if (dmAt(cx, mn, 0u64) == b'_' && dmAt(cx, mn, 1u64) == b'C') {
        let a = dmAt(cx, mn, 2u64)
        let b = dmAt(cx, mn, 3u64)
        if (a == b'G' && (b == b'P' || b == b'F')) {
            return dmGlobalInit(cx)
        }
        if (a == b'P' && b == b'I') {
            dmStep(cx, 4u64)
            return dmPkgAndNested(cx, false, true)
        }
    }
    let lambda = dmFind(cx, mn, dmLit8(cx, 0x2e6164626d616c24u64, 8u64) /* "$lambda." */)
    if (dmLen(mn) > 9u64 && lambda != DM_NPOS) {
        let di = diNew(cx, dmFrom(mn, lambda + 1u64), TK_LAMBDA)
        ds(di, DI_PKG, dmSub(mn, 0u64, lambda))
        return di
    }
    if (dmLen(mn) > 5u64 && dmFind(cx, mn, dmLit8(cx, 0x6c61657224u64, 5u64) /* "$real" */) != DM_NPOS) {
        return diNew(cx, dmSub(mn, 0u64, dmLen(mn) - 5u64), TK_NAME)
    }
    if (dmAt(cx, mn, 0u64) == b'_' && dmAt(cx, mn, 1u64) == b'C' && dmAt(cx, mn, 2u64) == b'V') {
        let end = dmFindCh(cx, mn, b'$', 0u64)
        hs(cx, DM_MN, dmCat(cx, dmLit8(cx, 0x435fu64, 2u64) /* "_C" */, dmSub(mn, 3u64, end - 3u64)))
        let di = dmDecl(cx)
        diAppend(cx, di, DI_NAME, dmLit32(cx, 0x656c69706d6f633cu64, 0x6172656e65672072u64, 0x3e646574u64, 0x0u64, 20u64) /* "<compiler generated>" */)
        ds(di, DI_TYPE, TK_WRAPPED)
        return di
    }
    return dmDecl(cx)
}

// Demangles `name[0, len)` using `[scratch, scratch + cap)` as working memory.
//
// `out` receives four words: full-name address and length, package-name address and length; both
// texts live in the scratch buffer. With `EH_DEMANGLE_CLASS_TYPE` the first text is the simple class
// name. Returns 0 when the scratch buffer is too small (retry with a larger one), 1 otherwise.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehDemangle(name: UInt64, len: UInt64, flags: UInt64, scratch: UInt64, cap: UInt64, out: UInt64): UInt64 {
    if (cap < DM_HDR_BYTES || len > cap - DM_HDR_BYTES || len > 0x3FFFFFFFu64) {
        return 0u64
    }
    let cx = scratch
    rawMemZero(cx, DM_HDR_BYTES)
    hs(cx, DM_CAP, if (cap > 0xFFFFFFF8u64) { 0xFFFFFFF8u64 } else { cap & (!7u64) })
    hs(cx, DM_USED, DM_HDR_BYTES)
    hs(cx, DM_VALID, 1u64)
    hs(cx, DM_SIMPLIFY, flags & EH_DEMANGLE_SIMPLIFY_GENERICS)
    let off = dmAlloc(cx, len)
    if (off == 0u64) {
        return 0u64
    }
    rawMemCopy(cx + off, name, len)
    hs(cx, DM_MN, dmStr(off, len))
    hs(cx, DM_DUMP, dmStr(off, len))
    var text = 0u64
    var pkg = 0u64
    if ((flags & EH_DEMANGLE_CLASS_TYPE) != 0u64) {
        text = diIdentifier(cx, dmClass(cx))
    } else {
        let di = dmDemangle(cx)
        text = diFullName(cx, di, 0u64)
        pkg = dg(di, DI_PKG)
    }
    rawWriteU64(out, cx + (text >> 32u64))
    rawWriteU64(out + 8u64, dmLen(text))
    rawWriteU64(out + 16u64, cx + (pkg >> 32u64))
    rawWriteU64(out + 24u64, dmLen(pkg))
    return if (hg(cx, DM_OVF) != 0u64) { 0u64 } else { 1u64 }
}
