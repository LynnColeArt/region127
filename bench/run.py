"""Run the load driver against fresh server processes, one at a time."""
import argparse
import csv
import http.client
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time


def memory(pid):
    """Linux resident memory and lifetime resident high-water mark, in KiB."""
    try:
        rows = Path(f"/proc/{pid}/status").read_text().splitlines()
    except FileNotFoundError:
        return "", ""
    values = {row.split(":")[0]: row.split()[1] for row in rows if row.startswith(("VmRSS:", "VmHWM:"))}
    return values.get("VmRSS", ""), values.get("VmHWM", "")


def ready(proc, addr, start):
    # Measure the first useful response including process launch and polling.
    while time.monotonic() < start + 60:
        if proc.poll() is not None:
            raise ChildProcessError(f"server exited with {proc.returncode}")
        conn = http.client.HTTPConnection(addr, timeout=10)
        try:
            conn.request("PUT", "/bench-readiness")
            response = conn.getresponse()
            response.read()
            if response.status != 200:
                raise RuntimeError(f"readiness PUT returned {response.status}")
            return (time.monotonic() - start) * 1000
        except ConnectionRefusedError:
            time.sleep(.001)
        finally:
            conn.close()
    raise TimeoutError("server not ready")


def run(args, name, trial, size, out):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    addr = f"127.0.0.1:{port}"
    cmd = {"zig": [args.zig, "-addr", addr], "go": [args.go, "-addr", addr],
           "java": ["java", "-Dquarkus.http.host=127.0.0.1", f"-Dfloci.port={port}",
                    f"-Dfloci.base-url=http://{addr}", "-Dfloci.storage.mode=memory",
                    "-Dquarkus.log.level=WARN", "-jar", args.java / "quarkus-run.jar"]}[name]
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as log:
        print(f"Starting round {trial} on {name}", file=sys.stderr, flush=True)
        start = time.monotonic()
        proc = sp.Popen(cmd, cwd=tmp, stdout=log, stderr=log)
        try:
            startup = ready(proc, addr, start)
            initial, _ = memory(proc.pid)
            rows = sp.check_output([args.driver, addr, str(args.count), name, str(trial)],
                                   text=True, cwd=tmp, timeout=1200)
            rss, peak = memory(proc.pid)
            if proc.poll() is not None:
                raise ChildProcessError(f"server exited with {proc.returncode}")
            for row in csv.reader(rows.splitlines()):
                out.writerow([trial, name, size, *row, f"{startup:.3f}", initial, rss, peak])
            sys.stdout.flush()
            print(f"Finished {name} in {time.monotonic()-start:.1f}s", file=sys.stderr, flush=True)
        except Exception:
            log.seek(max(0, log.tell() - 4000))
            print(log.read().decode(errors="replace"), file=sys.stderr)
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=2 if name == "java" else .25)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("zig", "go", "java", "driver"):
        parser.add_argument(arg, type=lambda s: Path(s).resolve())
    parser.add_argument("--rounds", type=int, default=os.getenv("ROUNDS", "6"))
    parser.add_argument("--count", type=int, default=os.getenv("COUNT", "12000"))
    args = parser.parse_args()
    if args.count < 8 or args.count % 8 or args.rounds < 1:
        parser.error("COUNT must be a positive multiple of 8 and ROUNDS must be positive")
    sizes = {"zig": args.zig.stat().st_size, "go": args.go.stat().st_size,
             "java": sum(f.stat().st_size for f in args.java.rglob("*") if f.is_file())}
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow("round server bytes op clients operations requests ops_s p50_us p95_us p99_us "
                 "startup_ms initial_rss_kib final_rss_kib peak_rss_kib".split())
    order = list(sizes)
    for i in range(args.rounds):
        for name in order[i % 3:] + order[:i % 3]:
            run(args, name, i + 1, sizes[name], out)


if __name__ == "__main__":
    main()
