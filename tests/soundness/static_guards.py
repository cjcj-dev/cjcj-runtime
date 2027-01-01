#!/usr/bin/env python3
"""Structural static guards and the cross-repo TypeInfo ABI contract.

  guard 1  rt_wasm: no whole-struct write-back of a shared CjwExecContext / CjwMonitorScope
  guard 2  fixed-capacity tables must not drop an insert silently when they are full
  guard 3  rt_loader / rt_api: "is this a generic instance" goes through tiIsGenericInstance
  guard 4  TypeInfo layout, enum bits and kinds agree across runtime, cjcj and stdlib

usage: static_guards.py [--root RT] [--cjcj DIR] [--stdlib DIR]
exit:  0 all guards pass, 1 violations, 2 bad invocation

Matching runs on source with comments and string contents blanked, so prose never
triggers a guard. Allowlists name functions, not lines. An anchor that disappears from a
repo that is present is a failure: a guard that no longer finds its subject proves nothing.

Known limits: guard 1 follows an alias only when it is bound directly to ctxPtr(..) or
CPointer<CjwExecContext|CjwMonitorScope>(..). Guard 2 sees named fixed capacities compared
directly in an `if`; it does not follow a capacity through a local or judge `return false`.
"""
import argparse
import re
import sys
from pathlib import Path

INIT_MARK = "INIT_STRUCT_WRITE_OK"
CACHE_MARK = "BOUNDED_CACHE_OK"

# ---- Source model ---------------------------------------------------------------------


def blank(text, keep_strings=False):
    """Blank comments (and string contents) with spaces; offsets and lines are unchanged."""
    out = list(text)
    n = len(text)

    def wipe(a, b):
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    def comment(i):
        if text.startswith("//", i):
            end = text.find("\n", i)
            return n if end < 0 else end
        depth, j = 1, i + 2
        while j < n and depth:
            if text.startswith("/*", j):
                depth, j = depth + 1, j + 2
            elif text.startswith("*/", j):
                depth, j = depth - 1, j + 2
            else:
                j += 1
        return j

    def string(i):
        quote = text[i]
        delim = quote * 3 if text.startswith(quote * 3, i) else quote
        j = i + len(delim)
        while j < n:
            if text[j] == "\\":
                j += 2
            elif text.startswith("${", j):
                j = code(j + 2, True)
            elif text.startswith(delim, j):
                return j + len(delim)
            elif text[j] == "\n" and len(delim) == 1:
                return j
            else:
                j += 1
        return n

    def code(i, nested=False):
        depth = 0
        while i < n:
            c = text[i]
            if text.startswith(("//", "/*"), i):
                end = comment(i)
                wipe(i, end)
                i = end
            elif c == "#" and re.match(r'#+["\']', text[i:i + 8]):
                hashes = len(re.match(r"#+", text[i:]).group())
                close = text.find(text[i + hashes] + "#" * hashes, i + hashes + 1)
                end = n if close < 0 else close + 1 + hashes
                if not keep_strings:
                    wipe(i + hashes + 1, end - hashes - 1)
                i = end
            elif c in "\"'":
                end = string(i)
                if not keep_strings:
                    wipe(i + 1, end - 1)
                i = end
            elif nested and c == "}" and depth == 0:
                return i + 1
            else:
                depth += (c == "{") - (c == "}")
                i += 1
        return i

    code(0)
    return "".join(out)


def close_of(text, start):
    """Offset just past the bracket matching the one at `start`."""
    pairs = {"(": ")", "{": "}", "[": "]"}
    opener, closer, depth = text[start], pairs[text[start]], 0
    for i in range(start, len(text)):
        if text[i] == opener:
            depth += 1
        elif text[i] == closer:
            depth -= 1
            if depth == 0:
                return i + 1
    return len(text)


class Source:
    def __init__(self, path, root):
        self.path = path
        self.rel = path.relative_to(root).as_posix()
        self.raw = path.read_text(encoding="utf-8")
        self.lines = self.raw.split("\n")
        self.code = blank(self.raw)
        self.funcs = []  # (name, params, body start, body end)
        for m in re.finditer(r"\bfunc\s+(\w+)\s*(?:<[^(){}]*>)?\s*\(", self.code):
            params_end = close_of(self.code, m.end() - 1)
            head = re.compile(r"\s*(?::[^{}=;]*?)?\{").match(self.code, params_end)
            if head and not re.search(r"\bfunc\b", head.group()):
                body = head.end() - 1
                self.funcs.append((m.group(1), self.code[m.end():params_end - 1], body,
                                   close_of(self.code, body)))

    def line(self, offset):
        return self.code.count("\n", 0, offset) + 1

    def func(self, offset):
        inside = [f for f in self.funcs if f[2] <= offset < f[3]]
        return max(inside, key=lambda f: f[2]) if inside else ("<top>", "", 0, len(self.code))

    def marked(self, mark, start, end=None):
        """`// mark` on any line of [start, end], or on the line directly above."""
        first = self.line(start)
        last = self.line(end if end is not None else start)
        return any(re.search(r"//.*\b" + mark + r"\b", text)
                   for text in self.lines[max(first - 2, 0):last])


class Report:
    def __init__(self):
        self.failed = False

    def guard(self, title, findings, notes=(), skipped=False):
        for item in findings:
            print("  " + item)
        for note in notes:
            print("  note: " + note)
        state = "FAIL" if findings else "SKIP" if skipped else "PASS"
        self.failed |= bool(findings)
        print(f"{state} {title}" + (f" ({len(findings)})" if findings else ""))


def sources(root, patterns):
    files, missing = [], []
    for pattern in patterns:
        found = sorted(root.glob(pattern))
        if not found:
            missing.append(f"{pattern}: no source files; the guard has nothing to check")
        files += [Source(p, root) for p in found]
    return files, missing


# ---- Guard 1 --------------------------------------------------------------------------

# (file, function): why a whole-struct write cannot race with another thread there.
G1_ALLOW = {
    ("packages/rt_wasm/wasm_alloc_test.cj", "testReenterMonitorAndMtWait"):
        "first write into a fresh calloc buffer, before it is published",
}
SHARED = r"(?:ctxPtr\s*\(|CPointer\s*<\s*(?:CjwExecContext|CjwMonitorScope)\s*>\s*\()"


def guard1(root, report):
    files, findings = sources(root, ["packages/rt_wasm/*.cj"])
    anchored = False
    for src in files:
        anchored |= "func ctxPtr" in src.code
        hits = {}
        for m in re.finditer(r"\bscopePtr\s*(?=\.\s*write\s*\(\s*0\w*\s*,)", src.code):
            hits[m.start()] = "scopePtr"
        for m in re.finditer(r"(?<!func )(?<!\w)" + SHARED, src.code):
            end = close_of(src.code, m.end() - 1)
            if re.compile(r"\s*\.\s*write\s*\(\s*0\w*\s*,").match(src.code, end):
                hits[m.start()] = src.code[m.start():end]
                continue
            bound = re.search(r"\b(?:let|var)\s+(\w+)\s*(?::[^=\n]+)?=\s*(?:unsafe\s*\{\s*)?$",
                              src.code[:m.start()][-160:])
            if bound and not re.compile(r"\s*\.").match(src.code, end):
                stop = src.func(m.start())[3]
                alias = re.compile(r"\b" + bound.group(1) + r"\s*\.\s*write\s*\(\s*0\w*\s*,")
                for use in alias.finditer(src.code, end, stop):
                    hits[use.start()] = bound.group(1)
        for offset, what in sorted(hits.items()):
            name = src.func(offset)[0]
            if (src.rel, name) not in G1_ALLOW and not src.marked(INIT_MARK, offset):
                findings.append(f"{src.rel}:{src.line(offset)}: {name}: {what}.write(0, ..) "
                                "rewrites the whole shared struct; store the field instead")
    if files and not anchored:
        findings.append("packages/rt_wasm: anchor `func ctxPtr` not found")
    report.guard("guard1 wasmStructRmw", findings)


# ---- Guard 2 --------------------------------------------------------------------------

CAP = r"[A-Z][A-Z0-9_]*?(?:MAX_[A-Z0-9_]+|_MAX|_CAP|_CAPACITY)|MAX_[A-Z0-9_]+"
FULL = re.compile(r"(\w+|\))\s*(?:>=|==)\s*(" + CAP + r")\b(?:\s*\*\s*\w+)?\s*(?=\)|&&|\|\|)")
ROOM = re.compile(r"\b(\w+)\s*<\s*(" + CAP + r")\b\s*(?=\)|&&|\|\|)")
STORE = re.compile(r"\b(?:rawWrite\w*|rawMem(?:Zero|Copy)\w*|atomicStore\w*|memSt\w*|zSt\w*"
                   r"|\w*Publish\w*)\s*\(|\.\s*write\s*\(")
SILENT = re.compile(r"\breturn\b[ \t]*(?:0(?:x0+)?(?:[iu]\d+)?)?[ \t]*(?=$|[;}\n])")
LOUD = re.compile(r"\w*(?:[Gg]row|[Rr]ealloc|[Aa]bort|[Ff]atal|[Pp]anic)\w*\s*\(")


def own_level(body):
    """`body` without its nested blocks, so only statements it always runs remain."""
    out, depth = [], 0
    for c in body:
        depth -= c == "}"
        out.append(c if depth <= 0 or c == "\n" else " ")
        depth += c == "{"
    return "".join(out)


def guard2(root, report):
    files, findings = sources(root, [
        "packages/rt_loader/src/*.cj", "packages/rt_zgc_cycle/src/*.cj",
        "packages/rt_sched/*.cj", "packages/rt_sync/src/*.cj"])
    for src in files:
        seen = set()
        for m in re.finditer(r"\bif\s*\(", src.code):
            cond_end = close_of(src.code, m.end() - 1)
            brace = re.compile(r"\s*\{").match(src.code, cond_end)
            if not brace:
                continue
            cond = src.code[m.end() - 1:cond_end]
            end = close_of(src.code, brace.end() - 1)
            body = src.code[brace.end():end - 1]
            name, params, _, func_end = src.func(m.start())
            if src.marked(CACHE_MARK, m.start(), end):
                continue
            why = None
            full = FULL.search(cond)
            room = ROOM.search(cond)
            if full:
                is_param = re.search(r"\b" + re.escape(full.group(1)) + r"\s*!?\s*:", params)
                # Without a later store this is a lookup or a range check, not an insert.
                if (not is_param and SILENT.search(own_level(body)) and not LOUD.search(body)
                        and STORE.search(src.code, end, func_end)):
                    cap, why = full.group(2), "skips the store and returns a bare 0 or unit"
            if room and not why:
                # `if (n < CAP) { ..; count = n + 1 }` with nothing for the full case.
                bump = re.search(r"\b" + room.group(1) + r"\s*\+\s*1\w*", body)
                rest = src.code[end:func_end - 1]
                handled = (re.match(r"\s*else\b", rest)
                           or any(f.group(2) == room.group(2) for f in FULL.finditer(rest)))
                if re.search(r"\breturn\b", own_level(body)):
                    # The full case is the code after the `if`; a drop does nothing there.
                    left = re.sub(r"\w*[Uu]nlock\w*\s*\([^()]*\)", "", SILENT.sub("", rest))
                    handled = handled or left.strip()
                if bump and STORE.search(body) and not handled:
                    cap, why = room.group(2), "skips the append and has no else"
            if why and (name, cap) not in seen:
                seen.add((name, cap))
                findings.append(f"{src.rel}:{src.line(m.start())}: {name}: {why} when "
                                f"{cap} is reached")
    report.guard("guard2 silentCapDrop", findings)


# ---- Guard 3 --------------------------------------------------------------------------

# (file, function): (number of raw zero-tests expected, why the raw count is right there).
G3_ALLOW = {
    ("packages/rt_loader/src/reflect_meta.cj", "tiIsGenericInstance"): (1, "the predicate itself"),
    ("packages/rt_loader/src/object_model.cj", "omTypeGetFinalizeMethod"):
        (1, "selects TypeInfo or TypeTemplate storage; arrays have no source template"),
    ("packages/rt_loader/src/type_info.cj", "tiVExtensionDataStart"):
        (1, "selects TypeInfo or TypeTemplate storage; arrays have no source template"),
    ("packages/rt_loader/src/type_info.cj", "timSubtypeSlow"):
        (1, "arity of a function signature tuple, compared with the target's arity"),
    ("packages/rt_api/src/rt_apply.cj", "rtApplyImpl"):
        (2, "value layout of a declaring struct or enum without a reflection version"),
}
COUNT = re.compile(r"\brawReadU8\s*\(|\btiTypeArgCount\s*\(")
ZERO_TEST = re.compile(r"\s*\)*\s*(?:(?:==|!=|>|<=)\s*0(?:[iu]\d+)?|(?:>=|<)\s*1(?:[iu]\d+)?)(?!\w)")


def guard3(root, report):
    files, findings = sources(root, ["packages/rt_loader/src/*.cj", "packages/rt_api/src/*.cj"])
    helper, found = False, {}
    for src in files:
        helper |= re.search(r"\bfunc\s+tiIsGenericInstance\b", src.code) is not None
        for m in COUNT.finditer(src.code):
            if src.code[:m.start()].endswith("func "):
                continue
            end = close_of(src.code, m.end() - 1)
            call = src.code[m.start():end]
            if call.startswith("rawRead") and not re.search(r"\bTI_OFF_TYPE_ARGS_NUM\b", call):
                continue
            spots = []
            if ZERO_TEST.match(src.code, end):
                spots.append((m.start(), end))
            bound = re.search(r"\b(?:let|var)\s+(\w+)\s*(?::[^=\n]+)?=\s*(?:\w+\s*\(\s*)?$",
                              src.code[:m.start()][-120:])
            if bound:
                stop = src.func(m.start())[3]
                for use in re.compile(r"\b" + bound.group(1) + r"\b").finditer(src.code, end, stop):
                    if ZERO_TEST.match(src.code, use.end()):
                        spots.append(use.span())
            for start, stop in spots:
                # Naming all three count-less generic kinds alongside is the same predicate.
                near = src.code[start:stop + 220].split("{")[0].split("\n\n")[0]
                if all(re.search(r"KIND_" + k + r"\b", near)
                       for k in ("RAWARRAY", "VARRAY", "CPOINTER")):
                    continue
                key = (src.rel, src.func(start)[0])
                found.setdefault(key, []).append((src.line(start), call))
    for (rel, name), hits in sorted(found.items()):
        allowed = G3_ALLOW.get((rel, name), (0, ""))[0]
        if len(hits) > allowed:
            for line, call in hits:
                findings.append(f"{rel}:{line}: {name}: zero-test of {call} misses RawArray, "
                                "VArray and CPointer; use tiIsGenericInstance")
    if files and not helper:
        findings.append("packages/rt_loader: anchor `func tiIsGenericInstance` not found")
    report.guard("guard3 genericInstancePredicate", findings)


# ---- Guard 4 --------------------------------------------------------------------------

# Field, size (P = pointer), rt_loader TI_OFF_*, rt_wasm CJW_TI_*_OFFSET, cjcj *Offset.
TYPE_INFO = [
    ("name", "P", "NAME", "NAME", "typeInfoName"),
    ("type", 1, "TYPE", "KIND", "type"),
    ("flag", 1, "FLAG", "FLAG", "flag"),
    ("fieldNum", 2, "FIELD_NUM", "FIELDNUM", "fieldNum"),
    ("instanceSize", 4, "INSTANCE_SIZE", "SIZE", "instanceSize"),
    ("gctib", "P", "GCTIB", "GCTIB", "gctib"),
    ("uuid", 4, "UUID", "UUID", "uuid"),
    ("align", 1, "ALIGN", "ALIGN", "align"),
    ("typeArgsNum", 1, "TYPE_ARGS_NUM", "TYPEARGNUM", "typeArgsNum"),
    ("validInheritNum", 2, "VALID_INHERIT_NUM", "INHERITNUM", "validInheritNum"),
    ("fieldOffsets", "P", "FIELD_OFFSETS", "OFFSETS", "fieldOffsets"),
    ("sourceGeneric", "P", "SOURCE_GENERIC", "SOURCE_GENERIC", "sourceGeneric"),
    ("typeArgs", "P", "TYPE_ARGS", "TYPEARGS", "typeArgs"),
    ("fields", "P", "FIELDS", "FIELDS", "fields"),
    ("super", "P", "SUPER", "SUPER", "superTypeInfo"),
    ("vExtension", "P", "VEXT", "EXTDEF", "vExtensionDataStart"),
    ("mTableDesc", "P", "MTABLE_DESC", "MTABLE", "mTableDesc"),
    ("reflect", "P", "REFLECT", "REFLECT", "reflectInfo"),
]
ENUM_BITS = {"KIND0": 0x2000, "KIND1": 0x4000, "KIND2": 0x8000, "PARSED": 0x00800000}
TEMP_ENUM = 132
ARCH64, ARCH32 = ("x86_64", "aarch64"), ("arm", "wasm32")


def layout(pointer):
    offsets, at = {}, 0
    for field, size, *_ in TYPE_INFO:
        size = pointer if size == "P" else size
        at = (at + size - 1) // size * size
        offsets[field] = at
        at += size
    return offsets, at


def constants(text):
    """name -> [(value or None, line, @When condition or None)] for simple definitions."""
    code = blank(text, keep_strings=True)
    raw = {}
    pattern = re.compile(r"(?:@When\s*\[([^\]]*)\]\s*)?(?:\b(?:public|internal|private|protected|"
                         r"static)\s+)*\b(?:const|let)\s+(\w+)\s*(?::\s*\w+)?\s*=\s*([^\n;]+)")
    for m in pattern.finditer(code):
        raw.setdefault(m.group(2), []).append(
            (m.group(3).strip(), code.count("\n", 0, m.start(2)) + 1, m.group(1)))

    def value(expr, depth=0):
        shift = re.fullmatch(r"(.+?)\s*<<\s*(.+)", expr)
        if shift:
            a, b = value(shift.group(1), depth), value(shift.group(2), depth)
            return None if a is None or b is None else a << b
        lit = re.fullmatch(r"(-?)\s*(0x[0-9a-fA-F_]+|0b[01_]+|\d[\d_]*)(?:[iu](?:8|16|32|64))?",
                           expr)
        if lit:
            number = int(lit.group(2).replace("_", ""), 0)
            return -number if lit.group(1) else number
        if depth < 4 and len(raw.get(expr, ())) == 1:
            return value(raw[expr][0][0], depth + 1)
        return None

    return {k: [(value(e), line, when) for e, line, when in v] for k, v in raw.items()}


def active(when, arch):
    """Evaluate an @When condition for `arch`; None if it uses anything but arch tests."""
    if when is None:
        return True
    expr = re.sub(r'\barch\s*(==|!=)\s*"(\w+)"',
                  lambda m: str((arch == m.group(2)) == (m.group(1) == "==")), when)
    expr = expr.replace("&&", " and ").replace("||", " or ")
    expr = re.sub(r"!(?!=)", " not ", expr)
    if not re.fullmatch(r"(?:\s|\(|\)|\b(?:True|False|and|or|not)\b)+", expr):
        return None
    return eval(expr, {"__builtins__": {}})  # only True/False/and/or/not/() reach here


def load(base, pattern, findings):
    table = {}
    paths = sorted(base.glob(pattern))
    if not paths:
        findings.append(f"{base / pattern}: anchor not found")
    for path in paths:
        for name, defs in constants(path.read_text(encoding="utf-8")).items():
            table.setdefault(name, []).extend(
                (v, f"{path.relative_to(base).as_posix()}:{line}", when) for v, line, when in defs)
    return table


def expect(table, name, want, repo, findings, normal=lambda v: v, show=str):
    """Every definition of `name` must equal `want`, and there must be at least one."""
    if name not in table:
        findings.append(f"{repo}: anchor {name} not found")
    for value, where, _ in table.get(name, ()):
        if value is None or normal(value) != want:
            got = "not a plain constant" if value is None else show(normal(value))
            findings.append(f"{repo}/{where}: {name} is {got}, contract says {show(want)}")


def runtime_contract(root, findings):
    off64, _ = layout(8)
    off32, size32 = layout(4)
    loader = load(root, "packages/rt_loader/src/*.cj", findings)
    wasm = load(root, "packages/rt_wasm/*.cj", findings)
    for field, _, rt, cjw, _ in TYPE_INFO:
        expect(loader, "TI_OFF_" + rt, off64[field], "runtime", findings)
        expect(wasm, f"CJW_TI_{cjw}_OFFSET", off32[field], "runtime", findings)
    expect(wasm, "CJW_TI_STRUCT_SIZE", size32, "runtime", findings)
    for bit, want in ENUM_BITS.items():
        suffix = r"\w*MODIFIER_PARSED" if bit == "PARSED" else r"\w*MODIFIER_ENUM_" + bit
        names = [n for n in loader if re.fullmatch(suffix, n)]
        if not names:
            findings.append(f"runtime: anchor for enum modifier {bit} not found")
        for name in names:
            expect(loader, name, want, "runtime", findings, show=hex)
    byte = lambda v: v & 0xFF
    expect(loader, "META_KIND_TEMP_ENUM", TEMP_ENUM, "runtime", findings, byte)
    expect(loader, "TI_KIND_TEMP_ENUM", TEMP_ENUM, "runtime", findings, byte)
    expect(wasm, "CJW_KIND_TEMP_ENUM", TEMP_ENUM, "runtime", findings, byte)


def cjcj_contract(cjcj, findings):
    base = "packages/codegen/src/"
    table = load(cjcj, base + "RuntimeLayout.cj", findings)
    off64, _ = layout(8)
    path = cjcj / (base + "RuntimeLayout.cj")
    if path.is_file():
        code = blank(path.read_text(encoding="utf-8"))
        m = re.search(r"\bclass\s+TypeInfoLayout\s*\{", code)
        if not m:
            findings.append(f"cjcj/{base}RuntimeLayout.cj: anchor TypeInfoLayout not found")
        else:  # other layouts in this file reuse the field names
            first, last = (code.count("\n", 0, p) + 1 for p in (m.start(), close_of(code, m.end() - 1)))
            table = {n: [d for d in defs if first <= int(d[1].rsplit(":", 1)[1]) <= last]
                     for n, defs in table.items()}
            table = {n: defs for n, defs in table.items() if defs}
            for index, (field, *_, name) in enumerate(TYPE_INFO):
                expect(table, name + "Offset", off64[field], "cjcj", findings)
                expect(table, name + "Index", index, "cjcj", findings)
    kinds = load(cjcj, base + "ArenaCGTypeInfos.cj", findings)
    expect(kinds, "UG_COMMON_ENUM_KIND", TEMP_ENUM, "cjcj", findings, lambda v: v & 0xFF)

    meta = cjcj / (base + "CJNativeGenMetadata.cj")
    text = blank(meta.read_text(encoding="utf-8"), keep_strings=True) if meta.is_file() else ""
    for bit in (0, 1, 2):
        if f'"enumKind{bit}"' not in text:
            findings.append(f'cjcj/{base}CJNativeGenMetadata.cj: anchor "enumKind{bit}" not found')

    rel = base + "IRBuilderTypeInfo.cj"
    path = cjcj / rel
    if not path.is_file():
        findings.append(f"cjcj/{rel}: anchor not found")
        return
    src = Source(path, cjcj)
    text = blank(src.raw, keep_strings=True)
    names, loads = [], 0
    for m in re.finditer(r"\bCreate\w*Load\s*\(", text):
        end = close_of(src.code, m.end() - 1)
        if '"ti.align"' not in text[m.start():end]:
            continue
        loads += 1
        bound = re.search(r"\b(?:let|var)\s+(\w+)\s*(?::[^=\n]+)?=\s*(?:\w+\.)?$",
                          text[:m.start()][-120:])
        if bound:
            names.append((bound.group(1), end, src.func(m.start())[3]))
    if not loads:
        findings.append(f'cjcj/{rel}: anchor load of "ti.align" not found')
    for m in re.finditer(r"\bCreateSExt\w*\s*\(", src.code):
        args = text[m.end():close_of(src.code, m.end() - 1)]
        if '"ti.align"' in args or any(lo <= m.start() < hi and re.search(rf"\b{n}\b", args)
                                       for n, lo, hi in names):
            findings.append(f"cjcj/{rel}:{src.line(m.start())}: sign-extends ti.align; an "
                            "alignment of 128 becomes negative, use CreateZExt")


# cjcj-std keeps libs/ at the top level, the older stdlib repository under stdlib/.
STDLIB_REFLECT = ("libs/std/reflect", "stdlib/libs/std/reflect")


def stdlib_contract(stdlib, findings):
    reflect = next((d for d in STDLIB_REFLECT if (stdlib / d).is_dir()), STDLIB_REFLECT[0])
    table = load(stdlib, reflect + "/*.cj", findings)
    off64, _ = layout(8)
    off32, _ = layout(4)
    checks = [("UUID_OFFSET", off64["uuid"], off32["uuid"]),
              ("TYPE_INFO_KIND_OFFSET", off64["type"], None),
              ("TYPE_INFO_TYPE_ARGS_OFFSET", off64["typeArgs"], None),
              ("TYPE_INFO_SUPER_OFFSET", off64["super"], None)]
    for name, want64, want32 in checks:
        if name not in table:
            findings.append(f"stdlib: anchor {name} not found")
            continue
        for arch in ARCH64 + ARCH32:
            state = [(active(when, arch), v, where) for v, where, when in table[name]]
            odd = [where for on, _, where in state if on is None]
            if odd:
                findings.append(f"stdlib/{odd[0]}: {name}: @When condition not understood")
                break
            values = [v for on, v, _ in state if on]
            where = table[name][0][1]
            if arch in ARCH64 and values != [want64]:
                findings.append(f"stdlib/{where}: {name} on {arch} is {values}, "
                                f"contract says {want64}")
            # A 64-bit-only constant must not leak into a 32-bit build.
            elif arch in ARCH32 and values != ([] if want32 is None else [want32]):
                need = "it to be absent" if want32 is None else want32
                findings.append(f"stdlib/{where}: {name} on {arch} is {values}, "
                                f"contract says {need}")
    expect(table, "TYPE_KIND_TEMP_ENUM", TEMP_ENUM, "stdlib", findings, lambda v: v & 0xFF)


def sibling(root, repo, probes):
    names = [repo]
    if re.search(r"_rt$", root.name):
        names.insert(0, re.sub(r"_rt$", "_" + repo, root.name))
    for name in names:
        if any((root.parent / name / probe).is_dir() for probe in probes):
            return root.parent / name
    return None


def main():
    parser = argparse.ArgumentParser(description="Structural static guards for the runtime.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2],
                        help="cjcj-runtime checkout (default: this one)")
    parser.add_argument("--cjcj", type=Path, help="cjcj checkout (default: sibling directory)")
    parser.add_argument("--stdlib", type=Path, help="stdlib checkout (default: sibling directory)")
    parser.add_argument("--no-siblings", action="store_true", help="skip auto-discovered sibling repos")
    args = parser.parse_args()
    for path in (args.root, args.cjcj, args.stdlib):
        if path is not None and not path.is_dir():
            parser.error(f"{path} is not a directory")
    root = args.root.resolve()

    report = Report()
    guard1(root, report)
    guard2(root, report)
    guard3(root, report)

    darwin_macro_findings = []
    asm_dir = root / "packages" / "rt_asm" / "src" / "asm"
    # Darwin x86_64 and arm64 are built from the sources shared with ELF.
    shared = [asm_dir / name for name in (
        "00_x86_64.cj", "x86_64.cj", "rt_stubs_x86_64.cj", "cpu_gate_x86_64.cj",
        "00_context.cj", "aarch64.cj", "rt_stubs_aarch64.cj")]
    for asm_path in sorted([*asm_dir.glob("*darwin*.cj"), *shared]):
        rel = asm_path.relative_to(root)
        in_paramless_macro = None
        for lineno, line in enumerate(asm_path.read_text(encoding="utf-8").splitlines(), 1):
            stripped = line.split("//", 1)[0].split("#", 1)[0].strip()
            m_start = re.match(r"^\.macro\s+([A-Za-z_][A-Za-z0-9_]*)(.*)$", stripped)
            if m_start:
                name, rest = m_start.group(1), m_start.group(2).strip()
                in_paramless_macro = name if not rest else None
                continue
            if re.match(r"^\.endm\b", stripped):
                in_paramless_macro = None
                continue
            if in_paramless_macro is not None:
                m_bad = re.search(r"(?<!\$)\$[0-9]", stripped)
                if m_bad:
                    darwin_macro_findings.append(
                        f"{rel}:{lineno}: parameterless Darwin .macro {in_paramless_macro} contains "
                        f"'{m_bad.group(0)}' (Mach-O MC expands $[0-9] as empty positional arg; use .equ or $$): {stripped}"
                    )
    report.guard("guard5 darwin_paramless_macro_imm", darwin_macro_findings)

    findings = []
    runtime_contract(root, findings)
    report.guard("guard4 abi:runtime", findings)
    for repo, given, probes, check in (
            ("cjcj", args.cjcj, ("packages/codegen/src",), cjcj_contract),
            ("stdlib", args.stdlib, STDLIB_REFLECT, stdlib_contract)):
        where = given.resolve() if given else (None if args.no_siblings else sibling(root, repo, probes))
        if where is None:
            report.guard(f"guard4 abi:{repo}", [], ["no sibling checkout; pass --" + repo], True)
            continue
        findings = []
        check(where, findings)
        report.guard(f"guard4 abi:{repo} [{where}]", findings)
    return 1 if report.failed else 0


if __name__ == "__main__":
    sys.exit(main())
