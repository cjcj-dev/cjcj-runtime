"""Linkage gate for a built runtime tree.

An executable that links the static runtime exports its global symbols. If one
of them has the name of a libc function, that definition replaces libc's for the
whole process, and a forwarding stub resolves to itself. Every check fails
closed: a missing artifact, tool or system library is an error.
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

SYSTEM = ["libc.so.6", "libm.so.6", "libdl.so.2", "libpthread.so.0", "librt.so.1", "libgcc_s.so.1"]
DIRECTORIES = {
    "x86_64": ["/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64", "/usr/lib", "/usr/x86_64-linux-gnu/lib"],
    "aarch64": ["/usr/aarch64-linux-gnu/lib", "/lib/aarch64-linux-gnu", "/lib64", "/usr/lib"],
}
MACHINE = {"x86_64": 62, "aarch64": 183}
# C and POSIX names that no platform's runtime may define, whatever the host libc exports.
LIBC = set("""
abort accept bind calloc clock_gettime close connect dlclose dlopen dlsym environ errno execve exit
fcntl fork free getenv kill listen longjmp main malloc memcmp memcpy memmove memset mmap mprotect munmap
open poll posix_memalign printf pthread_create pthread_kill pthread_sigmask raise read realloc recv
select send setenv setjmp sigaction sigaddset sigaltstack sigemptyset siglongjmp signal sigprocmask
sigsuspend sigwait sleep socket strlen usleep vfork waitpid write
CreateFileW CreateThread ExitProcess GetLastError GetProcAddress LoadLibraryA LoadLibraryW Sleep
TlsAlloc VirtualAlloc VirtualFree WaitForSingleObject DllMain DllMainCRTStartup mainCRTStartup
mach_absolute_time os_unfair_lock_lock pthread_jit_write_protect_np
""".split())
MIN_RUNTIME = 1000
MIN_LIBC = 2000


def run(*command):
    done = subprocess.run([str(c) for c in command], text=True, capture_output=True)
    if done.returncode != 0:
        sys.exit(f"FAIL symbolHygiene: {' '.join(map(str, command))}: {done.stderr.strip()}")
    return done.stdout


def symbols(nm, path, *flags):
    """Names with their versions; archive member headers are dropped."""
    lines = (line.strip() for line in run(nm, "-j", *flags, path).splitlines())
    return {line for line in lines if line and not line.endswith(":")}


def bare(names):
    return {name.split("@")[0] for name in names}


def machine(path):
    """ELF e_machine, or None."""
    with path.open("rb") as file:
        header = file.read(20)
    return int.from_bytes(header[18:20], "little") if header[:4] == b"\x7fELF" else None


def system_symbols(nm, arch, required):
    found = set()
    for library in SYSTEM:
        paths = (Path(directory, library) for directory in DIRECTORIES[arch])
        path = next((p for p in paths if p.exists() and machine(p) == MACHINE[arch]), None)
        if path is None:
            if required or found:
                sys.exit(f"FAIL symbolHygiene: no {arch} {library} on this host")
            return None
        names = bare(symbols(nm, path, "-D", "--defined-only"))
        if library == "libc.so.6" and len(names) < MIN_LIBC:
            sys.exit(f"FAIL symbolHygiene: only {len(names)} symbols in {path}")
        found |= names
    return found


def sources(root):
    """Exports declared for the platforms that the host cannot link."""
    declared = {}
    text = (root / "src/windows_x86_64_exports.def").read_text()
    body = text.split("EXPORTS", 1)[1]
    declared["windows_x86_64_exports.def"] = {
        re.split(r"[\s=@]", line.strip())[0] for line in body.splitlines() if line.strip() and ";" not in line[:5]}
    bindings = (root / "src/native_bindings.txt").read_text().splitlines()
    declared["native_bindings.txt"] = {
        line.split("=")[0].strip() for line in bindings if "=" in line and not line.startswith("#")}
    for name, names in declared.items():
        if len(names) < 100:
            sys.exit(f"FAIL symbolHygiene: cannot parse {name}")
    text = (root / "src/local_export.map").read_text()
    exported = re.sub(r"#.*", "", text).split("global:", 1)[1].split("local:", 1)[0]
    patterns = [p for p in re.split(r"[;\s]+", exported) if p]
    return declared, patterns


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="runtime source tree")
    parser.add_argument("--nm", required=True)
    parser.add_argument("--out", type=Path, required=True, help="build output with lib/ and runtime/")
    parser.add_argument("--tuple", default="linux_x86_64_cjnative")
    args = parser.parse_args()

    errors = []
    system = set(LIBC)
    checked = []
    # The libraries of the target are required, those of the other architecture optional.
    for arch in DIRECTORIES:
        names = system_symbols(args.nm, arch, arch in args.tuple)
        if names is not None:
            system |= names
            checked.append(arch)
    if not any(arch in args.tuple for arch in checked):
        sys.exit(f"FAIL symbolHygiene: no system libraries for {args.tuple}")
    shared = args.out / "runtime/lib" / args.tuple / "libcangjie-runtime.so"
    static = args.out / "lib" / args.tuple / "libcangjie-runtime.a"
    exported = bare(symbols(args.nm, shared, "-D", "--defined-only"))
    artifacts = {shared: exported}
    for path in sorted((args.out / "lib" / args.tuple).iterdir()):
        if path.suffix in (".a", ".o"):
            artifacts[path] = bare(symbols(args.nm, path, "-g", "--defined-only"))
    if static not in artifacts or min(len(artifacts[static]), len(exported)) < MIN_RUNTIME:
        sys.exit("FAIL symbolHygiene: the runtime archive or library is missing or empty")

    declared, patterns = sources(args.root)
    for name, names in [(path.name, names) for path, names in artifacts.items()] + list(declared.items()):
        for symbol in sorted(names & system):
            errors.append(f"{name} defines the system symbol {symbol}")
    for pattern in patterns:
        prefix = pattern.rstrip("*")
        if pattern in system or (pattern.endswith("*") and any(s.startswith(prefix) for s in system)):
            errors.append(f"local_export.map exports system symbols: {pattern}")

    # `ld` keeps a version in the name of an undefined symbol of an object file.
    for path in artifacts:
        if path != shared:
            for symbol in sorted(s for s in symbols(args.nm, path) if "@" in s):
                errors.append(f"{path.name} has the versioned reference {symbol}")
    for symbol in sorted(artifacts[static] - exported):
        errors.append(f"{static.name} leaks the internal symbol {symbol}")
    for symbol in sorted(exported - artifacts[static]):
        errors.append(f"{static.name} lacks the exported symbol {symbol}")

    if errors:
        more = f"\n  and {len(errors) - 20} more" if len(errors) > 20 else ""
        sys.exit("FAIL symbolHygiene:\n  " + "\n  ".join(errors[:20]) + more)
    print(f"PASS symbolHygiene ({args.tuple}, {len(exported)} exports, {len(system)} system symbols of {'+'.join(checked)})")


if __name__ == "__main__":
    main()
