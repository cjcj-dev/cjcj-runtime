#!/usr/bin/env python3
"""Alternate fresh 8 GiB HTTP benchmark servers using a configured server binary and loadgen.

The defaults reproduce the 128-client stdx_opt workload. Set STDX=stock for
the release HTTP library. SERVER_CPUS and CLIENT_CPUS accept taskset lists.
On a busy host, PAIRED_CPUS=0-15/16-31 runs both variants concurrently and
swaps the two CPU groups each round. Each group includes its load generator.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
from statistics import median
import subprocess as sp
import time

bench = Path(os.getenv("HTTP_BENCH", "/tmp/http_bench"))
sdk = Path(os.environ["CANGJIE_HOME"])
release = Path(os.getenv("CJ_RELEASE", str(sdk.parent.parent)))
server_bin = Path(os.getenv("SERVER_BIN", str(bench / "server_8g")))
target = "linux_x86_64_cjnative"
libs = [release / "stdx" / target / "dynamic/stdx", sdk / "runtime/lib" / target,
        sdk / "lib" / target, sdk / "third_party/llvm/lib"]
stdx = os.getenv("STDX", "opt")
if stdx == "opt":
    libs.insert(0, bench / "stdx_opt")
elif stdx != "stock":
    raise ValueError("STDX must be stock or opt")
variants = [bench / "lib_final", Path(os.getenv("CANDIDATE", bench / "lib_b1a_s5"))]
seconds = float(os.getenv("SECONDS_PER_RUN", "3"))
warmup = float(os.getenv("WARMUP_SECONDS", "2"))
connections = os.getenv("CONNECTIONS", "128")
rounds = int(os.getenv("ROUNDS", "5"))


def affinity(name, group):
    cpus = group or os.getenv(name)
    return ["taskset", "-c", cpus] if cpus else []


def sample(lib, group=None):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    env = dict(os.environ, cjHeapSize="8GB", BENCH_PORT=str(port),
               LD_LIBRARY_PATH=":".join(map(str, [lib, *libs])))
    server = sp.Popen([*affinity("SERVER_CPUS", group), server_bin], env=env, stdout=sp.DEVNULL)
    proc = Path(f"/proc/{server.pid}")
    try:
        for _ in range(100):
            if server.poll() is not None:
                raise RuntimeError(f"server exited {server.returncode}")
            try:
                client = socket.create_connection(("127.0.0.1", port), timeout=3)
                break
            except ConnectionRefusedError:
                time.sleep(.03)
        else:
            raise TimeoutError("server startup")
        with client:
            client.sendall(b"GET /helloworld HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            reply = client.makefile("rb").read()
            assert reply.startswith(b"HTTP/1.1 200") and reply.endswith(b"\r\n\r\nhelloworld"), reply
        assert b"content-length: 10\r\n" in reply.lower(), reply
        maps = (proc / "maps").read_text()
        assert str((lib / "libcangjie-runtime.so").resolve()) in maps
        assert str((libs[0] / "libstdx.net.http.so").resolve()) in maps
        cmd = [*affinity("CLIENT_CPUS", group), bench / "loadgen", str(port), "8", connections, str(seconds), str(warmup)]
        result = sp.check_output(cmd, text=True, timeout=seconds + warmup + 20).strip()
        assert server.poll() is None and " err=0 " in result and " ok=0 " not in result, result
        stats = {line.split(':')[0]: int(line.split()[1]) / 1024
                 for line in (proc / "status").read_text().splitlines()
                 if line.startswith(("VmRSS:", "VmHWM:"))}
        faults = int((proc / "stat").read_text().split()[9])
        print(f"{lib.name} RSS={stats['VmRSS']:.1f} peak={stats['VmHWM']:.1f} MiB "
              f"minor_faults={faults} {result}", flush=True)
        return float(result.split()[0].split("=")[1]), stats["VmRSS"], stats["VmHWM"], faults
    finally:
        server.terminate()
        server.wait(timeout=5)


if __name__ == "__main__":
    print(f"stdx={stdx}, {rounds} rounds, c={connections}, {warmup}s warmup, {seconds}s measured", flush=True)
    samples = {lib: [] for lib in variants}
    groups = os.getenv("PAIRED_CPUS", "").split("/")
    if groups != [""] and (len(groups) != 2 or not all(groups)):
        raise ValueError("PAIRED_CPUS requires two CPU lists separated by /")
    if len(groups) == 2:
        print("Simultaneous server and client groups", *groups, flush=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        for i in range(rounds):
            order = variants if i % 2 == 0 else variants[::-1]
            if len(groups) == 2:
                results = list(pool.map(sample, order, groups))
                for lib, result in zip(order, results):
                    samples[lib].append(result)
            else:
                for lib in order:
                    samples[lib].append(sample(lib))
    for lib, values in samples.items():
        print(lib.name, "median RPS, RSS MiB, peak MiB, minor faults", *(round(median(v), 1) for v in zip(*values)))
