#!/usr/bin/env python3
"""Audits rt_zgc_cycle.

audit.py relocs <objdump-dr-output>   fail on forbidden relocations in any source function
                                      or on calls from one into cjc's package-init code
audit.py source <src-dir>             fail on functions missing a bare-metal annotation
"""
import pathlib
import re
import sys

FORBIDDEN = ["CJ_MCC_New", "CreateOverflowException", "CreateArithmeticException",
             "CJ_MCC_ThrowException", "CJ_MCC_C2NStub", "malloc"]
# cjc emits package-load code (`_CGP<pkg>...`, `<pkg>.cjstring.materialize.N`) into every
# package. It carries no source annotations, so it is listed but not counted.
GENERATED = re.compile(r"^_CGP|\.cjstring\.materialize\.")
ANNOTATIONS = ["@OverflowWrapping", "@NoHeapAlloc", "@NoStackGrow", "@NoWriteBarrierRec"]


def relocs(path):
    symbol, functions, total, hits = "", 0, 0, []
    for line in open(path):
        header = re.match(r"^[0-9a-f]+ <(.+)>:$", line)
        if header:
            symbol = header.group(1)
            functions += 1
        elif "R_X86_64_" in line:
            total += 1
            target = line.split("R_X86_64_", 1)[1].split()[1]
            hits += [(symbol, target) for name in FORBIDDEN
                     if re.search(r"(?<![A-Za-z0-9])" + name, target)]
            if GENERATED.search(target) and not GENERATED.search(symbol):
                hits.append((symbol, target))
    generated = [hit for hit in hits if GENERATED.search(hit[0])]
    hits = [hit for hit in hits if not GENERATED.search(hit[0])]
    for symbol, target in sorted(set(generated)):
        print(f"  generated {symbol} -> {target}")
    for symbol, target in sorted(set(hits)):
        print(f"  FORBIDDEN {symbol} -> {target}")
    print(f"  functions={functions} relocations={total} forbidden={len(hits)} in-generated-init={len(generated)}")
    if functions == 0 or total == 0:
        print("  nothing was disassembled")
        return 2
    return 1 if hits else 0


def source(root):
    count, bad = 0, []
    for path in sorted(pathlib.Path(root).glob("*.cj")):
        lines = path.read_text().splitlines()
        for i, line in enumerate(lines):
            if re.match(r"^\s*(public\s+|static\s+|mut\s+|unsafe\s+)*(func\s+\w|init\s*\()", line):
                count += 1
                above = " ".join(lines[max(0, i - 5):i])
                if not all(a in above for a in ANNOTATIONS):
                    bad.append(f"  UNANNOTATED {path.name}:{i + 1} {line.strip()}")
    print("\n".join(bad + [f"  functions={count} unannotated={len(bad)}"]))
    return 1 if bad or count == 0 else 0


sys.exit({"relocs": relocs, "source": source}[sys.argv[1]](sys.argv[2]))
