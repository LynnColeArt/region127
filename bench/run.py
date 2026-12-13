"""Run from the repository root after building all three servers and the driver."""
import os
import socket
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

zig = Path("zig-out/bin/flocizig").resolve()
go, java, driver = (Path(p).resolve() for p in sys.argv[1:4])
count = int(os.getenv("COUNT", "12000"))
rounds = int(os.getenv("ROUNDS", "3"))
assert count >= 8 and count % 8 == 0
sizes = {"zig": zig.stat().st_size, "go": go.stat().st_size,
         "java": sum(f.stat().st_size for f in java.rglob("*") if f.is_file())}
print("round,server,bytes,op,clients,requests,rps,p50_us,p95_us", flush=True)


def run(name, trial):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    addr = f"127.0.0.1:{port}"
    cmd = {"zig": [zig, "-addr", addr], "go": [go, "-addr", addr],
           "java": ["java", "-Dquarkus.http.host=127.0.0.1", f"-Dfloci.port={port}",
                    "-jar", java / "quarkus-run.jar"]}[name]
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as log:
        proc = sp.Popen(cmd, cwd=tmp, stdout=log, stderr=log)
        try:
            for _ in range(600):
                if proc.poll() is not None:
                    raise RuntimeError(name + " exited")
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=.2):
                        break
                except OSError:
                    time.sleep(.05)
            else:
                raise TimeoutError(name)
            rows = sp.check_output([driver, "http://" + addr, str(count),
                                    "/" if name == "java" else "/ddb/"], text=True, timeout=300)
            for line in rows.splitlines():
                if not line.startswith("warmup"):
                    print(trial, name, sizes[name], line, sep=",", flush=True)
        except Exception:
            log.seek(0)
            print(log.read().decode(errors="replace")[-3000:], file=sys.stderr)
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()


order = list(sizes)
for i in range(rounds):
    for name in order[i % 3:] + order[:i % 3]:
        run(name, i + 1)
