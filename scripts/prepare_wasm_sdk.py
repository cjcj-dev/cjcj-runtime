#!/usr/bin/env python3
"""Create an isolated SDK with matching Wasm runtime archives and std.runtime."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def link_children(source, dest, exclude):
    dest.mkdir(parents=True, exist_ok=True)
    for item in source.iterdir():
        if item.name not in exclude:
            (dest / item.name).symlink_to(item)


def build_std(sdk, source, dest, module, target):
    # Older SDKs lower getCjGCFreedSize to size_t. Bind the full-width
    # runtime function directly without changing the public Int64 API.
    with tempfile.TemporaryDirectory() as work:
        gc = Path(work) / "runtime_gc.cj"
        text = (source / gc.name).read_text()
        for old, new in [
            ("@Intrinsic\nfunc getCjGCFreedSize(): UIntNative",
             "@FastNative\nforeign func cjw_gc_freed_bytes(): UInt64"),
            ("Int64(getCjGCFreedSize())", "unsafe { Int64(cjw_gc_freed_bytes()) }"),
        ]:
            if text.count(old) != 1:
                raise ValueError(f"Unexpected std.runtime source, missing {old!r}")
            text = text.replace(old, new)
        gc.write_text(text)
        sources = [source / f"runtime_{name}.cj" for name in
                   ("memoryInfo", "processorInfo", "threadInfo")]
        # Match the browser SDK's std.runtime surface. It has no std.fs,
        # dumpHeapData(Path) or stopCPUProfiling(Path).
        if target == "wasm32-js":
            for i, marker in enumerate(("private const MAX_PATH_LENGTH", "public func stopCPUProfiling")):
                text = sources[i].read_text()
                end = text.rindex("@When[", 0, text.index(marker))
                local = Path(work) / sources[i].name
                local.write_text(text[:end].replace('@When[backend == "cjnative"]\nimport std.fs.*', ''))
                sources[i] = local
        subprocess.run([sdk / "bin/cjc", f"--target={target}", "--output-type=staticlib",
                        "-O2", gc, *sources, "-o", "std.runtime.a"], check=True, cwd=work,
                       env=dict(os.environ, CANGJIE_HOME=str(sdk)))
        shutil.copyfile(Path(work) / "std.runtime.a", dest / "libcangjie-std-runtime.a")
        # Optimized consumers can inline the getter from the module.
        shutil.copyfile(Path(work) / "std.runtime.cjo", module / "std.runtime.cjo")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new SDK directory")
    parser.add_argument("source", type=Path, help="matching stdlib/libs/std/runtime directory")
    parser.add_argument("builds", nargs="+", type=Path, help="Wasm CMake build directories")
    args = parser.parse_args()
    sdk = Path(os.environ["CANGJIE_HOME"]).resolve()
    out = args.output.absolute()
    out.mkdir(parents=True)
    link_children(sdk, out, {"third_party", "runtime", "lib", "modules"})
    for path, name in [("third_party", "llvm"), ("third_party/llvm", "bin"),
                       ("third_party/llvm/bin", "wasm-ld")]:
        link_children(sdk / path, out / path, {name})
    tools = out / "third_party/llvm/bin"
    (tools / "wasm-ld.real").symlink_to(sdk / "third_party/llvm/bin/wasm-ld")
    shutil.copy(Path(__file__).with_name("wasm_link.sh"), tools / "wasm-ld")
    archives = [next(b.resolve().glob("runtime/lib/wasm32_*_cjnative/libcangjie-runtime.a"))
                for b in args.builds]
    targets = {a.parent.name for a in archives}
    link_children(sdk / "lib", out / "lib", targets)
    link_children(sdk / "modules", out / "modules", targets)
    link_children(sdk / "runtime/lib", out / "runtime/lib", targets)
    for archive in archives:
        name = archive.parent.name
        (out / "runtime/lib" / name).symlink_to(archive.parent)
        lib = out / "lib" / name
        link_children(sdk / "lib" / name, lib, {"libcangjie-std-runtime.a"})
        modules = out / "modules" / name
        link_children(sdk / "modules" / name, modules, {"std"})
        link_children(sdk / "modules" / name / "std", modules / "std", {"std.runtime.cjo"})
        target = name.removesuffix("_cjnative").replace("_", "-")
        build_std(sdk, args.source.resolve(), lib, modules / "std", target)


if __name__ == "__main__":
    main()
