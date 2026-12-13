"""Run the load driver against fresh server processes, one at a time."""
import argparse
import csv
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time

HEADER = ("round server bytes op clients operations requests ops_s p50_us p95_us p99_us "
          "startup_ms initial_rss_kib final_rss_kib peak_rss_kib host_busy_pct").split()


def memory(pid):
    """Linux resident memory and lifetime resident high-water mark, in KiB."""
    try:
        rows = Path(f"/proc/{pid}/status").read_text().splitlines()
    except FileNotFoundError:
        return "", ""
    values = {row.split(":")[0]: row.split()[1] for row in rows if row.startswith(("VmRSS:", "VmHWM:"))}
    return values.get("VmRSS", ""), values.get("VmHWM", "")


def cpu_counters():
    """Linux system-wide busy/total ticks, including the benchmark itself."""
    try:
        with Path("/proc/stat").open() as file:
            fields = file.readline().split()
        # Exclude guest counters because they are included in user and nice.
        ticks = [int(n) for n in fields[1:9]]
        return sum(ticks) - ticks[3] - ticks[4], sum(ticks)
    except (OSError, IndexError, ValueError):
        return None


def cpu_percent(start, end):
    if not start or not end or end[1] <= start[1]:
        return ""
    return f"{100 * (end[0] - start[0]) / (end[1] - start[1]):.2f}"


def probe_vectors(addr, name):
    """Distinguish a missing service from a measured zero after the last timing."""
    conn = http.client.HTTPConnection(addr, timeout=10)
    try:
        conn.request("POST", "/", json.dumps({"vectorBucketName": "samples"}), {
            "Content-Type": "application/x-amz-json-1.0",
            "X-Amz-Target": "S3Vectors.CreateVectorBucket",
        })
        response = conn.getresponse()
        result = json.loads(response.read())
        code = result.get("__type", "supported")
        print(f"{name} S3Vectors.CreateVectorBucket returned {response.status} {code}", file=sys.stderr)
        if response.status != 404 or code != "UnknownOperationException":
            raise RuntimeError("Review the vector comparison for this version of Floci")
    finally:
        conn.close()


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
    java_options = ["-Dquarkus.http.host=127.0.0.1", f"-Dfloci.port={port}",
                    f"-Dfloci.base-url=http://{addr}", "-Dfloci.storage.mode=memory",
                    "-Dquarkus.log.level=WARN"]
    # The instruction-set study labels Zig and Go binaries with their target.
    wire = "java" if name == "native" else name.split("-")[0]
    if name == "java":
        cmd = ["java", *java_options, "-jar", args.java / "quarkus-run.jar"]
    elif name == "native":
        cmd = [args.native, *java_options]
    else:
        cmd = [getattr(args, name.replace("-", "_")), "-addr", addr]
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as log:
        print(f"Starting round {trial} on {name}", file=sys.stderr, flush=True)
        start = time.monotonic()
        proc = sp.Popen(cmd, cwd=tmp, stdout=log, stderr=log)
        try:
            startup = ready(proc, addr, start)
            initial, _ = memory(proc.pid)
            before = cpu_counters()
            rows = sp.check_output([args.driver, addr, str(args.count), wire, str(trial)],
                                   text=True, cwd=tmp, timeout=1200)
            busy = cpu_percent(before, cpu_counters())
            rss, peak = memory(proc.pid)
            if wire == "java" and trial == args.rounds:
                probe_vectors(addr, name)
            if proc.poll() is not None:
                raise ChildProcessError(f"server exited with {proc.returncode}")
            for row in csv.reader(rows.splitlines()):
                out.writerow([trial, name, size, *row, f"{startup:.3f}", initial, rss, peak, busy])
            sys.stdout.flush()
            print(f"Finished {name} in {time.monotonic()-start:.1f}s (host busy {busy}%)", file=sys.stderr, flush=True)
        except Exception:
            log.seek(max(0, log.tell() - 4000))
            print(log.read().decode(errors="replace"), file=sys.stderr)
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=2 if wire == "java" else .25)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()


def server_order(servers, trial):
    if len(servers) == 4:
        # Balanced Latin square. In each block of four trials every server
        # occupies each position once and follows each other server once.
        return [servers[(trial + i) % 4] for i in (0, 1, 3, 2)]
    return servers[trial % 3:] + servers[:trial % 3]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("zig", "go", "java", "driver"):
        parser.add_argument(arg, type=lambda s: Path(s).resolve())
    parser.add_argument("--native", type=lambda s: Path(s).resolve(), help="Floci native executable")
    parser.add_argument("--rounds", type=int, default=os.getenv("ROUNDS"))
    parser.add_argument("--count", type=int, default=os.getenv("COUNT", "12000"))
    args = parser.parse_args()
    if args.rounds is None:
        args.rounds = 8 if args.native else 6
    if args.count < 8 or args.count % 8 or args.rounds < 1:
        parser.error("COUNT must be a positive multiple of 8 and ROUNDS must be positive")
    sizes = {"zig": args.zig.stat().st_size, "go": args.go.stat().st_size,
             "java": sum(f.stat().st_size for f in args.java.rglob("*") if f.is_file())}
    if args.native:
        sizes["native"] = args.native.stat().st_size
    out = csv.writer(sys.stdout, lineterminator="\n")
    collect(args, sizes, out)


def collect(args, sizes, out):
    if work := os.environ.get("BENCH_STATE"):
        from checkpoint import create
        return create(Path(work), args, sizes, out)
    out.writerow(HEADER)
    order = list(sizes)
    for i in range(args.rounds):
        for name in server_order(order, i):
            run(args, name, i + 1, sizes[name], out)


if __name__ == "__main__":
    main()
