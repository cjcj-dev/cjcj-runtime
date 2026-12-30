#!/usr/bin/env python3
"""Exhaustive explicit-state checks for the runtime's concurrency protocols.

Pure Python 3, no dependencies.  Each fixed protocol must satisfy every
invariant over its whole reachable state space and reach its witness actions
(so a pass is not vacuous); each negative control must violate the named
invariant.  TLC and CBMC run as well when installed.

usage: verify_formal.py [-v] [--require-tlc] [--require-cbmc]
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import namedtuple

HERE = os.path.dirname(os.path.abspath(__file__))
VERBOSE = "-v" in sys.argv[1:]
MAX_STATES = 5_000_000
results = {"PASS": 0, "FAIL": 0, "SKIP": 0, "FIND": 0}


def report(kind, name, detail):
    results[kind] += 1
    print(f"[{kind}] {name}: {detail}", flush=True)


# ---------------------------------------------------------------- BFS engine
Result = namedtuple("Result", "states edges depth actions broken trace")


def explore(model):
    """BFS over all reachable states; stops at the first (shortest) violation."""
    init = model.init()
    parent = {init: None}
    level, depth, edges, actions = [init], 0, 0, set()

    def trace(s):
        out = []
        while parent[s] is not None:
            s, label = parent[s]
            out.append(label)
        return out[::-1]

    def broken(s):
        return next((n for n, inv in model.invariants.items() if not inv(s)), None)

    if broken(init):
        return Result(1, 0, 0, actions, broken(init), [])
    while level:
        nxt = []
        for s in level:
            for label, t in model.next(s):
                edges += 1
                actions.add(label.split("(")[0])
                if t in parent:
                    continue
                parent[t] = (s, label)
                bad = broken(t)
                if bad:
                    return Result(len(parent), edges, depth + 1, actions, bad, trace(t))
                nxt.append(t)
        if len(parent) > MAX_STATES:
            raise RuntimeError(f"state space exceeds {MAX_STATES}")
        level = nxt
        depth += bool(nxt)
    return Result(len(parent), edges, depth, actions, None, [])


def put(tup, i, v):
    return tup[:i] + (v,) + tup[i + 1:]


# ------------------------------------------- 1. PackageInitPurge.tla
Slot = namedtuple("Slot", "key st own fx gen")
PI = namedtuple("PI", "slots pc at seq fgen purges gen bad")


class PackageInit:
    KEY = (1, 1, 2, 1)
    NSLOTS, MAXPURGE = 2, 2
    witnesses = {"RelockRefuse", "BindAfterPurge", "Sleep", "Purge"}

    def __init__(self, revalidate=True, bump=False, check_strand=False):
        self.revalidate, self.bump = revalidate, bump
        self.invariants = {
            "NoStaleBind": lambda s: s.bad != "bind",
            "NoForeignResult": lambda s: s.bad != "result"}
        if check_strand:
            self.invariants = {"NoStrandedSleeper": lambda s: all(
                pc != "sleep" or s.slots[s.at[p]].st == "INIT" for p, pc in enumerate(s.pc))}

    def init(self):
        n = len(self.KEY)
        return PI((Slot(0, "UNINIT", 0, 0, 0),) * self.NSLOTS, ("idle",) * n,
                  (0,) * n, (0,) * n, (0,) * n, 0, 0, "none")

    def decide(self, name, s, p, i):
        sl = s.slots[i]
        if sl.st == "INIT" and sl.own != p + 1:
            return f"{name}Wait({p+1})", s._replace(pc=put(s.pc, p, "check"), seq=put(s.seq, p, sl.fx))
        if sl.st != "UNINIT":
            bad = "result" if sl.key != self.KEY[p] else s.bad
            return f"{name}Result({p+1})", s._replace(pc=put(s.pc, p, "done"), bad=bad)
        bad = "bind" if sl.key != self.KEY[p] or sl.gen != s.fgen[p] else s.bad
        verb = "BindAfterPurge" if s.purges else f"{name}Bind"
        return f"{verb}({p+1})", s._replace(
            slots=put(s.slots, i, sl._replace(st="INIT", own=p + 1)), pc=put(s.pc, p, "own"), bad=bad)

    def next(self, s):
        for p, pc in enumerate(s.pc):
            n, key = p + 1, self.KEY[p]
            if pc == "idle":
                keys = [sl.key for sl in s.slots]
                if key in keys:
                    i, t = keys.index(key), s
                elif 0 in keys:
                    i = keys.index(0)
                    fx = s.slots[i].fx if self.bump else 0
                    t = s._replace(slots=put(s.slots, i, Slot(key, "UNINIT", 0, fx, s.gen + 1)), gen=s.gen + 1)
                else:
                    yield f"BeginFull({n})", s._replace(pc=put(s.pc, p, "done"))
                    continue
                yield self.decide("Begin", t._replace(
                    at=put(s.at, p, i), fgen=put(s.fgen, p, t.slots[i].gen)), p, i)
                continue
            i = s.at[p]
            sl = s.slots[i]
            if pc == "check":
                yield f"Check({n})", s._replace(pc=put(s.pc, p, "wait" if sl.st == "INIT" else "relock"))
            elif pc == "wait":
                hit = sl.fx == s.seq[p]
                yield f"{'Sleep' if hit else 'FutexMiss'}({n})", s._replace(
                    pc=put(s.pc, p, "sleep" if hit else "relock"))
            elif pc == "sleep":
                yield f"SpuriousWake({n})", s._replace(pc=put(s.pc, p, "relock"))
            elif pc == "relock":
                if self.revalidate and sl.key != key:
                    yield f"RelockRefuse({n})", s._replace(pc=put(s.pc, p, "done"))
                else:
                    yield self.decide("Relock", s, p, i)
            elif pc == "own":
                woken = tuple("relock" if q == "sleep" and s.at[j] == i else q for j, q in enumerate(s.pc))
                for st in ("READY", "FAILED"):
                    yield f"Publish{st}({n})", s._replace(
                        slots=put(s.slots, i, sl._replace(st=st, own=0, fx=sl.fx + 1)), pc=put(woken, p, "done"))
        if s.purges < self.MAXPURGE:
            for k in (1, 2):
                hit = {i for i, sl in enumerate(s.slots) if sl.key == k and sl.st != "INIT"}
                if hit:
                    slots = tuple(Slot(0, "UNINIT", 0, sl.fx + 1 if self.bump else 0, 0) if i in hit else sl
                                  for i, sl in enumerate(s.slots))
                    pc = tuple("relock" if self.bump and q == "sleep" and s.at[j] in hit else q
                               for j, q in enumerate(s.pc))
                    yield f"Purge(pkg{k})", s._replace(slots=slots, pc=pc, purges=s.purges + 1)


# ------------------------------------------- 2. TimDescGrowPurge.tla
TD = namedtuple("TD", "owner buf cap descs frames purges tag bad")


class TimDesc:
    THREADS, MAXDEPTH, MAXTAG, MAXPURGE = 2, 3, 6, 2
    witnesses = {"EnterGrowNested", "FinishRelocated", "Purge"}

    def __init__(self, reread=True, purge_waits=True):
        self.reread, self.purge_waits = reread, purge_waits
        self.invariants = {
            "NoStaleWrite": lambda s: s.bad != "stale",
            "WriteHitsOwnDescriptor": lambda s: s.bad != "slot",
            "NoCompactionDuringBuild": lambda s: s.bad != "compact",
            "CountWithinCap": lambda s: len(s.descs) <= s.cap}

    def init(self):
        return TD(0, 1, 1, ((1, 2),), ((),) * self.THREADS, 0, 1, "none")

    def next(self, s):
        for t in range(self.THREADS):
            fr = s.frames[t]
            if s.owner in (0, t + 1) and s.tag < self.MAXTAG and len(fr) < self.MAXDEPTH:
                full = len(s.descs) >= s.cap
                buf, tag = s.buf + full, s.tag + 1
                yield f"Enter{'Grow' if full else ''}{'Nested' if fr else ''}({t+1})", s._replace(
                    owner=t + 1, buf=buf, cap=s.cap * 2 if full else s.cap, descs=s.descs + ((tag, 1),),
                    frames=put(s.frames, t, fr + ((len(s.descs), buf, tag),)), tag=tag)
            if fr:
                idx, cached, tag = fr[-1]
                target = s.buf if self.reread else cached
                for st in (0, 2):
                    bad, descs = s.bad, s.descs
                    if target != s.buf:
                        bad = "stale"
                    elif idx >= len(descs) or descs[idx][0] != tag:
                        bad = "slot"
                    else:
                        descs = put(descs, idx, (tag, st))
                    yield f"Finish{'Relocated' if cached != s.buf else ''}({t+1})", s._replace(
                        descs=descs, bad=bad, frames=put(s.frames, t, fr[:-1]),
                        owner=0 if len(fr) == 1 else s.owner)
        if s.purges < self.MAXPURGE and (s.owner == 0 or not self.purge_waits):
            for victim in [0] + [d[0] for d in s.descs if d[1] == 2]:
                yield f"Purge({victim})", s._replace(
                    descs=tuple(d for d in s.descs if d[1] == 2 and d[0] != victim),
                    purges=s.purges + 1, bad="compact" if s.owner else s.bad)


class TimDescIndexOnly(TimDesc):
    """The concrete damage of purging mid-build: the outer index goes astray."""
    def __init__(self):
        super().__init__(purge_waits=False)
        del self.invariants["NoCompactionDuringBuild"]


# ------------------------------------------- 3. WasmReenterMonitor.tla
WM = namedtuple("WM", "mutex list signaled popped reentered snap pc npc target left")


class WasmMonitor:
    WAITERS, NOTIFIER = 2, 99
    witnesses = {"NPopDuringReenter", "TestSignaled", "TestTimeout"}

    def __init__(self, targeted=True):
        self.targeted = targeted
        self.invariants = {
            "SignalNeverLost": lambda s: all(
                not s.popped[w] or s.target == w + 1 or (s.signaled[w] and s.pc[w] != "timeout")
                for w in range(self.WAITERS)),
            "NoDanglingWaiter": lambda s: all(
                s.pc[w] not in ("signaled", "timeout") or (s.reentered[w] and w + 1 not in s.list)
                for w in range(self.WAITERS))}

    def init(self):
        z = (0,) * self.WAITERS
        return WM(0, (), z, z, z, z, ("start",) * self.WAITERS, "idle", 0, 2)

    def next(self, s):
        for w in range(self.WAITERS):
            n, pc = w + 1, s.pc[w]
            go = lambda to, **kw: s._replace(pc=put(s.pc, w, to), **kw)
            if pc == "start" and not s.mutex:
                yield f"Enqueue({n})", go("wait", list=(n,) + s.list)
            elif pc == "wait":
                yield f"{'Awake' if s.signaled[w] else 'Timeout'}({n})", go("sample")
            elif pc == "sample":
                yield f"Sample({n})", go("lock", snap=put(s.snap, w, s.signaled[w]))
            elif pc == "lock" and not s.mutex:
                yield f"Lock({n})", go("write", mutex=n)
            elif pc == "write":
                sig = s.signaled if self.targeted else put(s.signaled, w, s.snap[w])
                yield f"WriteBack({n})", go("test", signaled=sig, reentered=put(s.reentered, w, 1))
            elif pc == "test":
                if s.signaled[w]:
                    yield f"TestSignaled({n})", go("signaled", mutex=0)
                else:
                    yield f"TestTimeout({n})", go("timeout", mutex=0, list=tuple(x for x in s.list if x != n))
        if s.npc == "idle" and s.left and not s.mutex:
            yield "NLock()", s._replace(mutex=self.NOTIFIER, npc="pop", left=s.left - 1)
        elif s.npc == "pop":
            if s.list:
                h = s.list[0]
                late = s.pc[h - 1] in ("sample", "lock")
                yield f"NPop{'DuringReenter' if late else ''}({h})", s._replace(
                    target=h, popped=put(s.popped, h - 1, 1), list=s.list[1:], npc="store")
            else:
                yield "NEmpty()", s._replace(npc="unlock")
        elif s.npc == "store":
            yield f"NStore({s.target})", s._replace(
                signaled=put(s.signaled, s.target - 1, 1), npc="unlock", target=0)
        elif s.npc == "unlock":
            yield "NUnlock()", s._replace(mutex=0, npc="idle")


# ------------------------------------------- 4. AtomicBufPool.tla
BP = namedtuple("BP", "slot pc hold")


class BufPool:
    CONSUMERS, PRODUCERS = 3, 2
    witnesses = {"TakePooled", "TakeEmpty", "PutDisplacing", "Donate"}

    def __init__(self, atomic=True, put_after_use=True):
        self.atomic, self.put_after_use = atomic, put_after_use

        def active(s):
            return [s.hold[c] for c in range(self.CONSUMERS) if s.pc[c] in ("use", "tail")]
        self.invariants = {
            "ExclusiveOwnership": lambda s: len(active(s)) == len(set(active(s))),
            "PooledNotActive": lambda s: s.slot not in active(s)}

    def init(self):
        n = self.CONSUMERS + self.PRODUCERS
        return BP(0, ("idle",) * n, (0,) * n)

    def next(self, s):
        def go(a, to, slot, hold):
            return BP(slot, put(s.pc, a, to), put(s.hold, a, hold))
        for a, pc in enumerate(s.pc):
            n, h = a + 1, s.hold[a]
            if pc == "idle":
                got = s.slot
                if a >= self.CONSUMERS or not got:
                    got = min(set(range(1, len(s.pc) + 3)) - {s.slot, *s.hold})
                if a >= self.CONSUMERS:
                    yield f"Produce({n})", go(a, "fill", s.slot, got)
                elif self.atomic or not s.slot:
                    yield f"Take{'Pooled' if s.slot else 'Empty'}({n})", go(a, "use", 0, got)
                else:
                    yield f"Load({n})", go(a, "loaded", s.slot, got)
            elif pc == "loaded":
                yield f"Clear({n})", go(a, "use", 0, h)
            elif pc == "use" and self.put_after_use:
                yield f"Put{'Displacing' if s.slot else ''}({n})", go(a, "idle", h, 0)
            elif pc == "use":
                yield f"EarlyPut({n})", go(a, "tail", h, h)
            elif pc == "tail":
                yield f"EndUse({n})", go(a, "idle", s.slot, 0)
            elif pc == "fill":
                yield f"Donate({n})", go(a, "idle", h, 0)


# ------------------------------------------- 5. C state machines
SC = namedtuple("SC", "pc cap need rounds copied")


class SessionCopy:
    """Copy of a session whose size a concurrent renewal may change (0..N).

    fixed: one size query, one bounded copy, short buffer => report and return.
    buggy: grow and retry until the size happens to be stable."""
    N = 4
    witnesses = {"CopyOk", "CopyShort"}

    def __init__(self, single=True):
        self.single = single
        self.invariants = {
            "AtMostOneRound": lambda s: s.rounds <= 1,
            "NoOverflow": lambda s: s.copied <= s.cap}

    def init(self):
        return SC("start", 0, 0, 0, 0)

    def next(self, s):
        sizes = range(self.N + 1)
        if s.pc == "start":
            for cap in sizes:
                for need in sizes:
                    yield f"Call(cap={cap};size={need})", SC("copy", cap, need, 0, 0)
        elif s.pc == "copy" and s.rounds < 3:
            if s.need <= s.cap:
                yield "CopyOk()", s._replace(pc="done", rounds=s.rounds + 1, copied=s.need)
            elif self.single:
                yield "CopyShort()", s._replace(pc="done", rounds=s.rounds + 1)
            else:
                for need in sizes:
                    yield f"Retry(size={need})", s._replace(cap=s.need, need=need, rounds=s.rounds + 1)


RC = namedtuple("RC", "ref freed closed pc tmp bad")


class RefCount:
    """Socket buffer: IO threads acquire/use/release against one closer.

    mode: cas    - CAS that refuses 0; every holder drops exactly one ref
          fetchadd - unconditional increment (resurrects a dead buffer)
          skipdrop - closer frees only if it sees ref == 1, else drops nothing"""
    IO = 3
    witnesses = {"CasOk", "CasRetry", "AcquireDead", "CloseLast", "ReleaseLast"}

    def __init__(self, mode="cas"):
        self.mode = mode
        done = ("done",) * (self.IO + 1)
        self.invariants = {
            "NoUseAfterFree": lambda s: s.bad != "uaf",
            "FreedAtMostOnce": lambda s: s.freed <= 1,
            "NoLeakAfterClose": lambda s: s.pc != done or s.freed == 1}

    def init(self):
        return RC(1, 0, 0, ("load",) * self.IO + ("close",), (0,) * self.IO, "none")

    def drop(self, s, a, name):
        ref = s.ref - 1
        return f"{name}{'Last' if ref == 0 else ''}({a+1})", s._replace(
            ref=ref, freed=s.freed + (ref == 0), pc=put(s.pc, a, "done"))

    def next(self, s):
        for a, pc in enumerate(s.pc):
            n = a + 1
            if pc == "load":
                if self.mode == "fetchadd":
                    yield f"FetchAdd({n})", s._replace(ref=s.ref + 1, pc=put(s.pc, a, "use"))
                elif s.ref == 0:
                    yield f"AcquireDead({n})", s._replace(pc=put(s.pc, a, "done"))
                else:
                    yield f"Load({n})", s._replace(pc=put(s.pc, a, "cas"), tmp=put(s.tmp, a, s.ref))
            elif pc == "cas":
                if s.ref == s.tmp[a]:
                    yield f"CasOk({n})", s._replace(ref=s.ref + 1, pc=put(s.pc, a, "use"))
                else:
                    yield f"CasRetry({n})", s._replace(pc=put(s.pc, a, "load"))
            elif pc == "use":
                yield f"Use({n})", s._replace(pc=put(s.pc, a, "release"), bad="uaf" if s.freed else s.bad)
            elif pc == "release":
                yield self.drop(s, a, "Release")
            elif pc == "close":
                if self.mode == "skipdrop" and s.ref != 1:
                    yield f"CloseSkip({n})", s._replace(closed=1, pc=put(s.pc, a, "done"))
                else:
                    label, t = self.drop(s, a, "Close")
                    yield label, t._replace(closed=1)


def escaped_len(n, width, guarded):
    """Worst-case JSON size, 6 bytes per input byte plus quotes, mod 2**width.
    Returns None when the guard rejects the input."""
    top = (1 << width) - 1
    if guarded and n > (top - 2) // 6:
        return None
    return (6 * n + 2) & top


def check_json():
    name = "JsonEscapeLen"
    for width in (8, 12, 16, 20):       # complete enumeration at reduced widths
        for n in range(1 << width):
            got = escaped_len(n, width, True)
            if got is not None and got != 6 * n + 2:
                return report("FAIL", f"{name}/fixed", f"width {width} wraps at len={n}")
    # 64-bit: 6n+2 is monotonic, so the largest accepted n decides every n.
    limit = ((1 << 64) - 3) // 6
    ok = (escaped_len(limit, 64, True) == 6 * limit + 2 and escaped_len(limit + 1, 64, True) is None
          and 6 * (limit + 1) + 2 >= 1 << 64 and 6 * ((1 << 32) - 1) + 2 < 1 << 64)
    report("PASS" if ok else "FAIL", f"{name}/fixed",
           f"widths 8/12/16/20 exhaustive; 64-bit bound tight at len={limit:#x}; any 32-bit len fits")
    n = next(n for n in range(((1 << 32) - 2) // 6, 1 << 32) if escaped_len(n, 32, False) != 6 * n + 2)
    report("PASS", f"{name}/neg:32-bit-unguarded",
           f"caught: len={n:#x} needs {6*n+2:#x}, computed {escaped_len(n, 32, False):#x}")


# ------------------------------------------- drivers
def check_fixed(name, model):
    r = explore(model)
    missing = model.witnesses - r.actions
    if r.broken:
        report("FAIL", f"{name}/fixed", f"{r.broken} violated: {' > '.join(r.trace)}")
    elif missing:
        report("FAIL", f"{name}/fixed", f"vacuous, never reached {sorted(missing)}")
    else:
        report("PASS", f"{name}/fixed", f"{r.states} states, {r.edges} edges, depth {r.depth}; "
               f"{len(model.invariants)} invariants, {len(model.witnesses)} witnesses reached")
    return r.states


def check_buggy(name, toggle, model, expect):
    r = explore(model)
    if r.broken == expect:
        report("PASS", f"{name}/neg:{toggle}", f"caught {expect} in {len(r.trace)} steps")
        if VERBOSE:
            print("         " + " > ".join(r.trace))
    else:
        report("FAIL", f"{name}/neg:{toggle}", f"expected {expect}, got {r.broken}")


def lint_tla(mod):
    tla = open(os.path.join(HERE, mod + ".tla"), encoding="utf-8").read()
    cfg = open(os.path.join(HERE, mod + ".cfg"), encoding="utf-8").read()
    errs = []
    if not re.search(rf"^-+ MODULE {mod} -+$", tla, re.M) or not re.search(r"^=+$", tla, re.M):
        errs.append("module header/footer")
    for name in re.findall(r"^(?:INIT|NEXT|INVARIANT)\s+(\w+)", cfg, re.M):
        if not re.search(rf"^{name} ==", tla, re.M):
            errs.append(f"undefined {name}")
    decl = re.search(r"^CONSTANTS(.*?)^VARIABLES", tla, re.M | re.S).group(1)
    declared = set(re.findall(r"\w+", re.sub(r"\\\*.*", "", decl)))
    assigned = set(re.findall(r"^\s+(\w+) =", cfg, re.M))
    if declared != assigned:
        errs.append(f"constants differ: {sorted(declared ^ assigned)}")
    return errs


def find_tlc():
    if shutil.which("tlc"):
        return [shutil.which("tlc")]
    java = os.environ.get("JAVA") or shutil.which("java")
    for jar in (os.environ.get("TLA2TOOLS_JAR"), os.path.join(HERE, "tla2tools.jar"),
                "/usr/local/lib/tla2tools.jar", "/usr/share/java/tla2tools.jar", "/opt/tla2tools.jar"):
        if java and jar and os.path.isfile(jar):
            return [java, "-XX:+UseParallelGC", "-cp", jar, "tlc2.TLC"]
    return None


TLC_RUNS = [  # module, constant to flip (None = fixed), expected violation
    ("PackageInitPurge", None, None),
    ("PackageInitPurge", "Revalidate", "NoStaleBind"),
    ("TimDescGrowPurge", None, None),
    ("TimDescGrowPurge", "ReReadDescs", "NoStaleWrite"),
    ("TimDescGrowPurge", "PurgeWaitsOwner", "NoCompactionDuringBuild"),
    ("WasmReenterMonitor", None, None),
    ("WasmReenterMonitor", "TargetedWrite", "SignalNeverLost"),
    ("AtomicBufPool", None, None),
    ("AtomicBufPool", "AtomicTake", "ExclusiveOwnership"),
    ("AtomicBufPool", "PutAfterUse", "PooledNotActive"),
]


def run_tlc(states):
    tlc = find_tlc()
    if not tlc:
        return report("FAIL" if "--require-tlc" in sys.argv else "SKIP", "TLC",
                      "not run: needs `tlc`, or java plus tla2tools.jar")
    for mod, flip, expect in TLC_RUNS:
        name = f"TLC {mod}/" + (f"neg:{flip}=FALSE" if flip else "fixed")
        with tempfile.TemporaryDirectory() as tmp:
            shutil.copy(os.path.join(HERE, mod + ".tla"), tmp)
            cfg = open(os.path.join(HERE, mod + ".cfg"), encoding="utf-8").read()
            if flip:
                cfg = cfg.replace(f"{flip} = TRUE", f"{flip} = FALSE")
            with open(os.path.join(tmp, mod + ".cfg"), "w", encoding="utf-8") as f:
                f.write(cfg)
            p = subprocess.run(tlc + ["-workers", "1" if flip else "auto", "-metadir",
                                      os.path.join(tmp, "meta"), mod],
                               cwd=tmp, text=True, capture_output=True, timeout=600)
        out = p.stdout + p.stderr
        violated = re.search(r"Invariant (\w+) is violated", out)
        found = re.findall(r"(\d+) distinct states found", out)
        if flip:
            ok = bool(violated) and violated.group(1) == expect
            detail = f"caught {expect}" if ok else f"expected {expect}, exit {p.returncode}"
        else:
            ok = p.returncode == 0 and "No error has been found" in out
            ok = ok and int(found[-1]) == states[mod]
            detail = f"{found[-1] if found else '?'} distinct states (Python BFS: {states[mod]})"
        report("PASS" if ok else "FAIL", name, detail)
        if not ok:
            print("\n".join(out.splitlines()[-25:]))


def run_cbmc():
    cbmc = shutil.which("cbmc")
    if not cbmc:
        return report("FAIL" if "--require-cbmc" in sys.argv else "SKIP", "CBMC", "not run: `cbmc` not found")
    for src, unwind, claim in (("session_copy", 5, "copy terminates after one round"),
                               ("sockbuf_refcnt", 26, "no use after free"),
                               ("json_escape_len", 2, "escaped length does not wrap")):
        for buggy in (False, True):
            cmd = [cbmc, os.path.join(HERE, "cbmc", src + ".c"), "--unwind", str(unwind)]
            if buggy:
                cmd.append("-DBUGGY")
            else:
                cmd.append("--unwinding-assertions")
            p = subprocess.run(cmd, text=True, capture_output=True, timeout=900)
            if buggy:
                ok, detail = f"{claim}: FAILURE" in p.stdout, f"caught: {claim}"
            else:
                ok, detail = "VERIFICATION SUCCESSFUL" in p.stdout, "all assertions hold"
            report("PASS" if ok else "FAIL", f"CBMC {src}/{'neg:BUGGY' if buggy else 'fixed'}",
                   detail if ok else f"unexpected result, exit {p.returncode}")
            if not ok:
                print("\n".join((p.stdout + p.stderr).splitlines()[-25:]))


def main():
    start = time.time()
    states = {}
    print("== Exhaustive BFS: concurrency protocols")
    states["PackageInitPurge"] = check_fixed("PackageInitPurge", PackageInit())
    check_buggy("PackageInitPurge", "no-revalidation", PackageInit(revalidate=False), "NoStaleBind")
    states["TimDescGrowPurge"] = check_fixed("TimDescGrowPurge", TimDesc())
    check_buggy("TimDescGrowPurge", "cached-descs", TimDesc(reread=False), "NoStaleWrite")
    check_buggy("TimDescGrowPurge", "purge-ignores-owner", TimDesc(purge_waits=False), "NoCompactionDuringBuild")
    check_buggy("TimDescGrowPurge", "purge-ignores-owner(index)", TimDescIndexOnly(), "WriteHitsOwnDescriptor")
    states["WasmReenterMonitor"] = check_fixed("WasmReenterMonitor", WasmMonitor())
    check_buggy("WasmReenterMonitor", "whole-struct-write", WasmMonitor(targeted=False), "SignalNeverLost")
    states["AtomicBufPool"] = check_fixed("AtomicBufPool", BufPool())
    check_buggy("AtomicBufPool", "load-then-store", BufPool(atomic=False), "ExclusiveOwnership")
    check_buggy("AtomicBufPool", "put-before-last-use", BufPool(put_after_use=False), "PooledNotActive")

    print("== Bounded checks: C state machines")
    check_fixed("SessionCopy", SessionCopy())
    check_buggy("SessionCopy", "retry-until-stable", SessionCopy(single=False), "AtMostOneRound")
    check_fixed("SockBufRefcount", RefCount())
    check_buggy("SockBufRefcount", "fetch-add-from-zero", RefCount("fetchadd"), "NoUseAfterFree")
    check_buggy("SockBufRefcount", "closer-skips-drop", RefCount("skipdrop"), "NoLeakAfterClose")
    check_json()

    print("== Liveness probe: PackageInit futex word across purge")
    r = explore(PackageInit(check_strand=True))
    if r.broken:
        report("FIND", "PackageInitPurge/as-written",
               "purge zeroes the futex word; a waiter can sleep with no waker: " + " > ".join(r.trace))
    else:
        report("PASS", "PackageInitPurge/as-written", "no stranded sleeper")
    remedy = PackageInit(bump=True, check_strand=True)
    remedy.invariants.update(PackageInit().invariants)
    check_fixed("PackageInitPurge+futex-bump-on-purge", remedy)

    print("== TLA+ / CBMC")
    for mod in states:
        errs = lint_tla(mod)
        report("FAIL" if errs else "PASS", f"lint {mod}", "; ".join(errs) or "spec and cfg names agree")
    run_tlc(states)
    run_cbmc()

    print(f"== {results['PASS']} passed, {results['FAIL']} failed, {results['SKIP']} skipped, "
          f"{results['FIND']} findings in {time.time() - start:.1f}s")
    return 1 if results["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main())
